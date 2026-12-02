@Tags(['native'])
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:opus_dart/opus_dart.dart';
import 'package:sqflite/sqflite.dart';

import 'package:libreomi/audio/opus_encoder.dart';
import 'package:libreomi/audio/wav.dart';
import 'package:libreomi/core/clock.dart';
import 'package:libreomi/core/models.dart';
import 'package:libreomi/data/recording_repo.dart';
import 'package:libreomi/session/recording_store.dart';
import 'package:libreomi/session/sdcard_import.dart';
import 'package:libreomi/transcription/transcriber.dart';

import '../data/test_db.dart';

/// Exercises the real Opus codec through the recording store: a live
/// capture is stored compressed, and the stored file must decode back
/// to the audio that was fed in, at a fraction of the WAV size, in a
/// shape the [FileTranscriber] seam can consume.
///
/// The codec needs the native libopus library, which `opus_flutter`
/// cannot load on a desktop test host — so this file loads the system
/// library directly, the same trick the sherpa native tests play with
/// their model directories. Where no system libopus exists (CI, most
/// machines), it registers a skipped placeholder instead:
///
/// ```bash
/// mise exec -- flutter test test/session/recording_store_native_test.dart
/// ```
void main() {
  if (!_initSystemOpus()) {
    test('recording store opus compression (skipped)', () {},
        skip: 'no system libopus library could be loaded; install '
            'libopus (or run on a device) to exercise the real codec.');
    return;
  }

  useFfiDatabaseFactory();

  late Directory tempDir;
  late Database db;
  late RecordingStore store;

  final t0 = DateTime.fromMillisecondsSinceEpoch(1700000000000);

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('recording_store_native');
    addTearDown(() async {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });
    db = await openTestDb();
    store = RecordingStore(
      database: () async => db,
      recordingsDirectory: () async => Directory('${tempDir.path}/recordings'),
      clock: FixedClock(t0),
      encoderFactory: () async => _NativeFrameEncoder(),
    );
  });

  Future<Recording> capture(String id, Uint8List pcm) async {
    store.captureStarted(id, t0);
    // Fed in one-second chunks, the way the phone-mic path delivers.
    const chunkBytes = wavSampleRate * 2;
    for (var offset = 0; offset < pcm.length; offset += chunkBytes) {
      final end = math.min(offset + chunkBytes, pcm.length);
      store.captureAudio(id, Uint8List.sublistView(pcm, offset, end));
    }
    store.captureEnded(id);
    await store.settle(id);
    final row = await RecordingRepo(db).byConversationId(id);
    expect(row, isNotNull);
    return row!;
  }

  test('a stored capture decodes back to the audio that was fed in',
      () async {
    final pcm = _speechLikePcm(3);
    final row = await capture('c1', pcm);
    expect(row.durationSeconds, 3.0);

    final frames = readFramedPackets(await File(row.audioPath).readAsBytes());
    expect(frames, hasLength(150)); // 3 s in 20 ms frames

    final decoded = _decodeAll(frames);
    final original = _samplesOf(pcm);
    // Frame-aligned input decodes to exactly its own length.
    expect(decoded.length, original.length);

    // Opus is lossy and delays the signal by a few milliseconds, so
    // fidelity is judged the way a listener would: the decoded audio,
    // aligned at its best lag, must track the original closely.
    final correlation = _bestCorrelation(decoded, original);
    expect(correlation, greaterThan(0.5),
        reason: 'decoded audio should track the original once aligned');
    final rmsRatio = _rms(decoded) / _rms(original);
    expect(rmsRatio, inInclusiveRange(0.8, 1.25),
        reason: 'decoded loudness should match the original');
  });

  test('the stored file is a small fraction of the WAV it replaces',
      () async {
    final pcm = _speechLikePcm(10);
    final row = await capture('c1', pcm);

    final wavBytes = wavHeaderSize + pcm.length;
    final fileBytes = await File(row.audioPath).length();
    expect(row.sizeBytes, fileBytes);
    final ratio = wavBytes / fileBytes;
    // ignore: avoid_print
    print('10 s of speech-like audio: WAV $wavBytes bytes, stored '
        '$fileBytes bytes (${ratio.toStringAsFixed(1)}x smaller)');
    expect(ratio, greaterThan(8),
        reason: 'Opus storage should land near a 10x reduction');
  });

  test('the file transcriber seam consumes a stored capture', () async {
    final pcm = _speechLikePcm(2);
    final row = await capture('c1', pcm);

    // The exact hand-off the SD-card import path performs — framed
    // packets, decode, WAV, FileTranscriber — run on a live capture's
    // stored file.
    final frames = readFramedPackets(await File(row.audioPath).readAsBytes());
    final decodedPcm = _decodeAllToBytes(frames);
    final wavFile = File('${tempDir.path}/seam.wav');
    await wavFile.writeAsBytes(buildWav(decodedPcm));

    final transcriber = _ContractFileTranscriber();
    final segments = await transcriber.transcribe(wavFile);
    expect(segments, hasLength(1));
    expect(segments.single.endTime, closeTo(2.0, 0.05));
  });
}

/// Loads the host's libopus for `opus_dart`. Returns false when no
/// candidate library opens — the skip gate at the top of this file.
bool _initSystemOpus() {
  for (final name in ['libopus.so.0', 'libopus.so', 'libopus.dylib']) {
    try {
      // The analyzer resolves opus_dart's conditional FFI export to
      // web_ffi's DynamicLibrary while the VM compiler — the one that
      // runs this test — resolves it to dart:ffi's, which is the type
      // this call receives at runtime.
      // ignore: argument_type_not_assignable
      initOpus(DynamicLibrary.open(name));
      return true;
    } catch (_) {
      // Not this name (or not this platform); try the next.
    }
  }
  return false;
}

/// The store-facing encoder, backed by the real codec.
class _NativeFrameEncoder implements OpusFrameEncoder {
  _NativeFrameEncoder()
      : _encoder = SimpleOpusEncoder(
          sampleRate: wavSampleRate,
          channels: wavChannels,
          application: Application.voip,
        );

  final SimpleOpusEncoder _encoder;

  @override
  Uint8List? encode(Int16List frameSamples) =>
      _encoder.encode(input: frameSamples);

  @override
  void dispose() => _encoder.destroy();
}

/// A [FileTranscriber] that enforces the seam's contract — the file
/// must parse as 16 kHz mono PCM16 WAV — and reports one segment
/// spanning it. The real implementations (Whisper worker, Deepgram
/// upload) are covered by their own tests; this one proves a stored
/// capture reaches the seam in the shape the seam demands.
class _ContractFileTranscriber implements FileTranscriber {
  @override
  Future<List<TranscriptSegment>> transcribe(File wav) async {
    final parsed = parseWav(await wav.readAsBytes());
    if (parsed.sampleRate != wavSampleRate ||
        parsed.channels != wavChannels ||
        parsed.bitsPerSample != wavBitsPerSample) {
      throw ArgumentError('not the seam format: ${wav.path}');
    }
    return [
      TranscriptSegment(
        text: 'decoded',
        speakerId: 0,
        startTime: 0,
        endTime: parsed.durationSeconds,
      ),
    ];
  }
}

Int16List _decodeAll(List<Uint8List> frames) {
  final decoder = SimpleOpusDecoder(
    sampleRate: wavSampleRate,
    channels: wavChannels,
  );
  try {
    final out = Int16List(frames.length * opusFrameSamples);
    var offset = 0;
    for (final frame in frames) {
      final samples = decoder.decode(input: frame);
      out.setRange(offset, offset + samples.length, samples);
      offset += samples.length;
    }
    return Int16List.sublistView(out, 0, offset);
  } finally {
    decoder.destroy();
  }
}

Uint8List _decodeAllToBytes(List<Uint8List> frames) {
  final samples = _decodeAll(frames);
  final bytes = Uint8List(samples.length * 2);
  final view = ByteData.sublistView(bytes);
  for (var i = 0; i < samples.length; i++) {
    view.setInt16(i * 2, samples[i], Endian.little);
  }
  return bytes;
}

Int16List _samplesOf(Uint8List pcm) {
  final view = ByteData.sublistView(pcm);
  final samples = Int16List(pcm.length ~/ 2);
  for (var i = 0; i < samples.length; i++) {
    samples[i] = view.getInt16(i * 2, Endian.little);
  }
  return samples;
}

/// Three-plus seconds of deterministic speech-like audio: a harmonic
/// stack under a syllable-rate envelope, with a breath of noise. A
/// pure tone would flatter the codec; this is closer to what it will
/// actually store.
Uint8List _speechLikePcm(int seconds) {
  final sampleCount = wavSampleRate * seconds;
  final samples = Int16List(sampleCount);
  final random = math.Random(42);
  for (var i = 0; i < sampleCount; i++) {
    final t = i / wavSampleRate;
    final burst = 0.5 +
        0.5 *
            math.sin(2 * math.pi * 4 * t +
                0.7 * math.sin(2 * math.pi * 0.9 * t));
    final f0 = 110 + 30 * math.sin(2 * math.pi * 0.7 * t);
    var s = 0.0;
    for (var h = 1; h <= 6; h++) {
      s += math.sin(2 * math.pi * f0 * h * t + h) / h;
    }
    s = s * 0.5 + (random.nextDouble() * 2 - 1) * 0.08;
    samples[i] = (s * burst * 16000).clamp(-32767, 32767).toInt();
  }
  final bytes = Uint8List(samples.length * 2);
  final view = ByteData.sublistView(bytes);
  for (var i = 0; i < samples.length; i++) {
    view.setInt16(i * 2, samples[i], Endian.little);
  }
  return bytes;
}

/// The best normalized cross-correlation between [decoded] and
/// [original] over every sub-frame lag, measured on a half-second
/// window one second in — past the encoder's attack, clear of the
/// ends.
double _bestCorrelation(Int16List decoded, Int16List original) {
  const start = wavSampleRate;
  const length = wavSampleRate ~/ 2;
  var best = -1.0;
  for (var lag = 0; lag < opusFrameSamples; lag++) {
    var num = 0.0, a = 0.0, b = 0.0;
    for (var i = 0; i < length; i++) {
      final x = original[start + i].toDouble();
      final y = decoded[start + i + lag].toDouble();
      num += x * y;
      a += x * x;
      b += y * y;
    }
    final corr = num / math.sqrt(a * b);
    if (corr > best) best = corr;
  }
  return best;
}

double _rms(Int16List samples) {
  var sum = 0.0;
  for (final s in samples) {
    sum += s * s;
  }
  return math.sqrt(sum / samples.length);
}
