/// The everything-else route: whole-file transcription through the
/// Batch API's general model (Phase 2, spec decision 2).
///
/// What is not kept is still transcribed with speaker labels (decision
/// 1 — diarization is required on both routes), but by a cheap general
/// model at batch prices (~$0.04/hr class) instead of the dedicated
/// transcription model, and the Batch API takes any length, so there
/// is no chunking. The tradeoff the spec accepts: batch turnaround is
/// asynchronous — up to 24 h by the API's own terms.
///
/// The wait here is bounded by the API client's batch poll knobs (the
/// production factory sets roughly ten minutes per pass). A job that
/// outlives the bound fails the pass, and the recording stays failed
/// for the next drain — which starts a *new* job, because the job's
/// operation name is not persisted anywhere yet. That is a known
/// Phase 2 limitation, not a silent behaviour: resuming a named job
/// across passes is the obvious follow-up, and the egress log's create
/// entry is where its name would be recovered from.
///
/// The upload is reported through `onBeforeSend` *before* it happens,
/// like every send in this phase.
library;

import 'dart:io';

import '../audio/wav.dart';
import '../core/models/transcript_segment.dart';
import 'gemini_api.dart';
import 'gemini_segments.dart';
import 'transcriber.dart';

/// The cheap general model for the batch route. A constant, like the
/// transcribe route's model: the split is a product decision.
const String geminiBatchModel = 'gemini-3.1-flash-lite';

class GeminiBatchTranscriber implements FileTranscriber {
  GeminiBatchTranscriber({
    required String apiKey,
    GeminiApiClient? api,
    this.onBeforeSend,
    this.model = geminiBatchModel,
    this.displayName = 'LibreOmi recording',
    Duration batchPollInterval = const Duration(seconds: 20),
    int batchPollAttempts = 30,
  })  : _api = api ??
            GeminiApiClient(
              apiKey: apiKey,
              batchPollInterval: batchPollInterval,
              batchPollAttempts: batchPollAttempts,
            ),
        _ownsApi = api == null;

  final GeminiApiClient _api;
  final bool _ownsApi;

  /// The egress seam: called (and awaited) before the upload.
  final GeminiSendLogger? onBeforeSend;

  final String model;
  final String displayName;

  @override
  Future<List<TranscriptSegment>> transcribe(File wav) async {
    try {
      final bytes = await wav.readAsBytes();
      // The batch route sends the file whole; parsing the header here
      // is the same malformed-input guard the other transcribers run,
      // so a non-WAV file fails before anything is uploaded or logged
      // as a send.
      parseWav(bytes);
      await onBeforeSend?.call(
        destination: 'gemini-batch',
        kind: 'audio',
        byteCount: bytes.length,
        note: '$model, batch job',
      );
      final uploaded = await _api.uploadFile(
        bytes,
        mimeType: 'audio/wav',
        displayName: displayName,
      );
      final active = await _api.awaitFileActive(uploaded);
      final jobName = await _api.createBatchJob(
        model: model,
        displayName: displayName,
        request: {
          'contents': [
            {
              'parts': [
                GeminiApiClient.filePart(active),
                GeminiApiClient.textPart(geminiTranscriptionPrompt),
              ],
            },
          ],
        },
      );
      final result = await _api.awaitBatchJob(jobName);
      if (result.errorMessage != null) {
        throw GeminiApiException(result.errorMessage!);
      }
      final segments = parseGeminiSegments(result.responseText ?? '');
      if (segments.isEmpty) {
        throw StateError('GeminiBatchTranscriber produced no segments');
      }
      return segments;
    } finally {
      if (_ownsApi) _api.close();
    }
  }
}
