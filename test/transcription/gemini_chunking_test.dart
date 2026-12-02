import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:libreomi/transcription/gemini_chunking.dart';

/// PCM16 mono at 16 kHz filled with a constant sample, with optional
/// silent spans (in seconds) zeroed out.
Uint8List pcmOf(
  double seconds, {
  int sample = 1000,
  List<(double, double)> silent = const [],
}) {
  final frames = (seconds * 16000).round();
  final bytes = Uint8List(frames * 2);
  final data = ByteData.sublistView(bytes);
  for (var i = 0; i < frames; i++) {
    data.setInt16(i * 2, sample, Endian.little);
  }
  for (final (from, to) in silent) {
    for (var i = (from * 16000).round(); i < (to * 16000).round(); i++) {
      data.setInt16(i * 2, 0, Endian.little);
    }
  }
  return bytes;
}

void main() {
  group('chunkPcmForTranscription', () {
    test('audio under the cap is one chunk', () {
      final chunks = chunkPcmForTranscription(pcmOf(120));
      expect(chunks, hasLength(1));
      expect(chunks.single.startSeconds, 0);
      expect(chunks.single.endSeconds, 120.0);
    });

    test('audio at exactly the cap is still one chunk', () {
      final chunks = chunkPcmForTranscription(
        pcmOf(geminiTranscribeMaxChunkSeconds.toDouble()),
      );
      expect(chunks, hasLength(1));
    });

    test('a cut prefers the quiet stretch before the cap', () {
      // 31 minutes of tone with a silent second at 29:30–29:31, inside
      // the search window before the 30-minute cap.
      final chunks = chunkPcmForTranscription(
        pcmOf(31 * 60, silent: [(29 * 60 + 30, 29 * 60 + 31)]),
      );
      expect(chunks, hasLength(2));
      // The first chunk ends inside the silent stretch, not at the cap.
      expect(chunks.first.endSeconds,
          inInclusiveRange(29 * 60 + 29.0, 29 * 60 + 31.0));
      expect(chunks[1].startSeconds, chunks.first.endSeconds);
      expect(chunks[1].endSeconds, 31 * 60.0);
      // The chunks tile the source with no gaps or overlaps in bytes.
      final total = chunks.fold<int>(0, (sum, c) => sum + c.pcm.length);
      expect(total, pcmOf(31 * 60).length);
    });

    test('continuous tone with no quiet is hard-cut at the cap', () {
      final chunks = chunkPcmForTranscription(pcmOf(31 * 60));
      expect(chunks, hasLength(2));
      expect(chunks.first.endSeconds,
          geminiTranscribeMaxChunkSeconds.toDouble());
      expect(chunks[1].startSeconds,
          geminiTranscribeMaxChunkSeconds.toDouble());
    });

    test('a 65-minute recording becomes three chunks under the cap', () {
      final chunks = chunkPcmForTranscription(pcmOf(65 * 60));
      expect(chunks, hasLength(3));
      for (final chunk in chunks) {
        expect(chunk.endSeconds - chunk.startSeconds,
            lessThanOrEqualTo(geminiTranscribeMaxChunkSeconds.toDouble()));
      }
      expect(chunks.last.endSeconds, 65 * 60.0);
    });
  });
}
