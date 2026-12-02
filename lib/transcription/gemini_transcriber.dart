/// The kept route: whole-file transcription on the dedicated
/// transcription model (Phase 2, spec decision 2).
///
/// Kept conversations are the ones that matter, and this is the route
/// that spends accuracy on them: `gemini-3.5-transcribe` (the spec's
/// named model), real diarization, and the audio chunked at the
/// model's 30-minute cap with the pieces stitched back together on
/// their offsets. Everything else takes [GeminiBatchTranscriber].
///
/// Implements the same `FileTranscriber` seam the SD-card importer
/// already uses, so the router drives it exactly like the offline file
/// transcriber. Every chunk's upload is reported through
/// `onBeforeSend` *before* it happens — the egress log's rule — and a
/// logger that throws aborts the pass.
library;

import 'dart:io';

import '../audio/wav.dart';
import '../core/models/transcript_segment.dart';
import 'gemini_api.dart';
import 'gemini_chunking.dart';
import 'gemini_segments.dart';
import 'transcriber.dart';

/// The dedicated transcription model the spec names for kept
/// conversations. A constant rather than a setting: the split route is
/// a product decision (decision 2), not a user preference.
const String geminiTranscribeModel = 'gemini-3.5-transcribe';

class GeminiTranscriber implements FileTranscriber {
  GeminiTranscriber({
    required String apiKey,
    GeminiApiClient? api,
    this.onBeforeSend,
    this.model = geminiTranscribeModel,
    this.displayName = 'LibreOmi recording',
    this.maxChunkSeconds = geminiTranscribeMaxChunkSeconds,
  })  : _api = api ?? GeminiApiClient(apiKey: apiKey),
        _ownsApi = api == null;

  final GeminiApiClient _api;
  final bool _ownsApi;

  /// The egress seam: called (and awaited) before each chunk's upload.
  final GeminiSendLogger? onBeforeSend;

  final String model;
  final String displayName;

  /// The per-call audio cap, in seconds. The model's real cap by
  /// default; a parameter so tests can chunk a few seconds of audio
  /// instead of thirty minutes.
  final int maxChunkSeconds;

  @override
  Future<List<TranscriptSegment>> transcribe(File wav) async {
    try {
      final bytes = await wav.readAsBytes();
      final parsed = parseWav(bytes);
      // The chunker does byte math on the WAV contract; anything else
      // would be cut at wrong offsets and uploaded as a mislabelled
      // WAV. The same guard the offline file transcriber runs.
      if (parsed.sampleRate != wavSampleRate ||
          parsed.channels != wavChannels ||
          parsed.bitsPerSample != wavBitsPerSample) {
        throw ArgumentError(
          'GeminiTranscriber requires ${wavSampleRate}Hz mono '
          '$wavBitsPerSample-bit PCM, got ${parsed.sampleRate}Hz '
          '${parsed.channels}-channel ${parsed.bitsPerSample}-bit audio '
          '(${wav.path})',
        );
      }
      final chunks = chunkPcmForTranscription(
        parsed.pcm,
        maxChunkSeconds: maxChunkSeconds,
      );
      final segments = <TranscriptSegment>[];
      for (var i = 0; i < chunks.length; i++) {
        final chunk = chunks[i];
        final chunkBytes = buildWav(chunk.pcm);
        await onBeforeSend?.call(
          destination: 'gemini-transcribe',
          kind: 'audio',
          byteCount: chunkBytes.length,
          note: chunks.length == 1
              ? '$model, whole file'
              : '$model, chunk ${i + 1} of ${chunks.length}',
        );
        final uploaded = await _api.uploadFile(
          chunkBytes,
          mimeType: 'audio/wav',
          displayName: displayName,
        );
        final active = await _api.awaitFileActive(uploaded);
        final responseText = await _api.generateContent(
          model: model,
          parts: [
            GeminiApiClient.filePart(active),
            GeminiApiClient.textPart(geminiTranscriptionPrompt),
          ],
        );
        for (final segment in parseGeminiSegments(responseText)) {
          segments.add(TranscriptSegment(
            text: segment.text,
            speakerId: segment.speakerId,
            startTime: segment.startTime + chunk.startSeconds,
            endTime: segment.endTime + chunk.startSeconds,
            isUser: segment.isUser,
          ));
        }
      }
      if (segments.isEmpty) {
        throw StateError('GeminiTranscriber produced no segments');
      }
      segments.sort((a, b) => a.startTime.compareTo(b.startTime));
      return segments;
    } finally {
      if (_ownsApi) _api.close();
    }
  }
}
