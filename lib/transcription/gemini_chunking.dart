/// Splits long PCM audio for the transcribe-model route (Phase 2).
///
/// The dedicated transcription model takes at most 30 minutes of audio
/// per call (spec, decision 2), so a kept conversation longer than
/// that is uploaded in chunks and the per-chunk segment lists are
/// stitched back together with each chunk's start offset. The batch
/// route does not chunk — the Batch API takes any length.
///
/// Pure byte math on the WAV contract (16 kHz mono PCM16), no I/O, so
/// the boundary behaviour is unit-testable without a model.
library;

import 'dart:typed_data';

import '../audio/wav.dart' show wavSampleRate;

/// One piece of a longer recording, with its place in the whole.
class PcmChunk {
  const PcmChunk({
    required this.pcm,
    required this.startSeconds,
    required this.endSeconds,
  });

  /// The chunk's PCM16 bytes, frame-aligned with the source.
  final Uint8List pcm;

  /// Where the chunk starts in the full recording, in seconds.
  final double startSeconds;

  /// Where the chunk ends in the full recording, in seconds.
  final double endSeconds;
}

/// The longest audio one transcribe-model call accepts, in seconds.
const int geminiTranscribeMaxChunkSeconds = 30 * 60;

/// Splits [pcm] into chunks of at most [maxChunkSeconds] each.
///
/// Cuts prefer quiet: the last [searchWindowSeconds] before each cap
/// are scanned in 20 ms frames and the cut lands on the quietest
/// frame, so a chunk boundary rarely lands mid-word. Audio with no
/// quiet in the window (a continuous tone, a loud room) is hard-cut at
/// the cap. The final chunk is whatever remains, however short.
///
/// Progress is guaranteed: each cut is at least
/// `maxChunkSeconds - searchWindowSeconds` past the previous one.
List<PcmChunk> chunkPcmForTranscription(
  Uint8List pcm, {
  int maxChunkSeconds = geminiTranscribeMaxChunkSeconds,
  int searchWindowSeconds = 60,
}) {
  final frameBytes = 2; // PCM16 mono: one sample is one frame.
  final totalFrames = pcm.length ~/ frameBytes;
  final totalSeconds = totalFrames / wavSampleRate;
  if (totalSeconds <= maxChunkSeconds) {
    return [
      PcmChunk(pcm: pcm, startSeconds: 0, endSeconds: totalSeconds),
    ];
  }

  final chunks = <PcmChunk>[];
  var startFrame = 0;
  while (true) {
    final remainingSeconds = (totalFrames - startFrame) / wavSampleRate;
    if (remainingSeconds <= maxChunkSeconds) {
      chunks.add(PcmChunk(
        pcm: Uint8List.sublistView(
          pcm,
          startFrame * frameBytes,
          totalFrames * frameBytes,
        ),
        startSeconds: startFrame / wavSampleRate,
        endSeconds: totalSeconds,
      ));
      return chunks;
    }
    final capFrame = startFrame + maxChunkSeconds * wavSampleRate;
    // The search window never reaches back past the chunk's own start:
    // with a cap smaller than the window (tests use caps of seconds)
    // an unclamped window would start before the audio does.
    final windowSeconds = searchWindowSeconds < maxChunkSeconds
        ? searchWindowSeconds
        : maxChunkSeconds;
    final cutFrame = _quietestFrameBefore(
      pcm,
      fromFrame: capFrame - windowSeconds * wavSampleRate,
      toFrame: capFrame,
    );
    chunks.add(PcmChunk(
      pcm: Uint8List.sublistView(
        pcm,
        startFrame * frameBytes,
        cutFrame * frameBytes,
      ),
      startSeconds: startFrame / wavSampleRate,
      endSeconds: cutFrame / wavSampleRate,
    ));
    startFrame = cutFrame;
  }
}

/// The start frame of the quietest 20 ms window in
/// `[fromFrame, toFrame)`, or [toFrame] itself when no window in the
/// range is notably quieter than the loudest — a continuous tone, or
/// pure silence throughout, has no better cut point than the cap.
/// "Notably quieter" is relative to the range's own loudest window:
/// the minimum must fall below half its energy. Energy is the sum of
/// squared samples; the comparisons are exact integer math.
int _quietestFrameBefore(
  Uint8List pcm, {
  required int fromFrame,
  required int toFrame,
}) {
  const windowFrames = wavSampleRate ~/ 50; // 20 ms.
  final data = ByteData.sublistView(pcm);
  final energies = <int>[];
  for (var frame = fromFrame; frame + windowFrames <= toFrame;
      frame += windowFrames) {
    var energy = 0;
    for (var i = 0; i < windowFrames; i++) {
      final sample = data.getInt16((frame + i) * 2, Endian.little);
      energy += sample * sample;
    }
    energies.add(energy);
  }
  if (energies.isEmpty) return toFrame;
  var minEnergy = energies.first;
  var maxEnergy = energies.first;
  var minIndex = 0;
  for (var i = 1; i < energies.length; i++) {
    if (energies[i] < minEnergy) {
      minEnergy = energies[i];
      minIndex = i;
    }
    if (energies[i] > maxEnergy) maxEnergy = energies[i];
  }
  if (minEnergy * 2 >= maxEnergy) return toFrame;
  return fromFrame + minIndex * windowFrames;
}
