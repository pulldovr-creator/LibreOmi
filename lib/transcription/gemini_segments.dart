/// The diarized-segment contract the Gemini routes share (Phase 2).
///
/// Both Gemini routes ask the model for the same thing — a JSON array
/// of segments with a speaker label, start/end in seconds, and the
/// text — and both parse the answer with [parseGeminiSegments], so the
/// "one output shape" of the design (`TranscriptSegment`, the shape
/// every backend produces) cannot drift between the accurate route and
/// the batch route. Full diarization is decision 1 in the spec: the
/// speaker labels are a required part of the output, not an extra.
///
/// The transcribe model can also produce word-level timestamps; the
/// prompt does not ask for them, because the one output shape has
/// nowhere to keep them. If a future phase wants words, they belong in
/// the shape first, not in a route-specific side channel.
library;

import 'dart:convert';

import '../core/models/transcript_segment.dart';

/// The prompt both Gemini routes send with the audio.
///
/// JSON-only output is asked for in plain words and the parser is
/// still defensive about fences and prose around the array — models
/// wrap, and a transcription pass is not the place to discover that.
/// Speaker labels are pinned to the `Speaker N` form so the parser's
/// numbering (and therefore the UI's "Speaker N" label) matches what
/// the model called them.
const String geminiTranscriptionPrompt = '''
Transcribe this audio recording, identifying who is speaking.

Return ONLY a JSON array. Each element is one segment of continuous speech by one speaker, an object with exactly these fields:
- "speaker": the speaker's label, "Speaker 1", "Speaker 2", and so on. Use the same label for the same person throughout, numbering speakers in the order they first speak.
- "start": when the segment starts, in seconds from the beginning of the audio (a number, decimals allowed).
- "end": when the segment ends, in seconds from the beginning of the audio.
- "text": the words spoken, verbatim, without the speaker label.

Order the segments by start time. If the recording contains no speech at all, return an empty array: []''';

/// Parses a Gemini transcription response into the one output shape.
///
/// Defensive by construction (the design's parser rule): code fences
/// and surrounding prose are stripped to the outermost JSON array,
/// timestamps may arrive as numbers or as `m:ss` / `h:mm:ss` strings,
/// and entries without usable text are dropped rather than failing the
/// whole pass. A response with no JSON array at all throws a
/// [FormatException] — that is a failed transcription, and the caller
/// keeps the recording for a later pass instead of storing a guess.
///
/// Speaker numbering: a label's trailing number is the segment's
/// speaker id (`Speaker 2` → 2), so the UI shows the label the model
/// used. A label with no number is assigned the next free id in
/// first-seen order, starting at 1.
List<TranscriptSegment> parseGeminiSegments(String responseText) {
  final start = responseText.indexOf('[');
  final end = responseText.lastIndexOf(']');
  if (start < 0 || end <= start) {
    throw const FormatException(
      'Gemini transcription response had no JSON array',
    );
  }
  final dynamic decoded;
  try {
    decoded = jsonDecode(responseText.substring(start, end + 1));
  } on FormatException {
    throw const FormatException(
      'Gemini transcription response was not valid JSON',
    );
  }
  if (decoded is! List) {
    throw const FormatException(
      'Gemini transcription response was not a JSON array',
    );
  }

  final speakerIds = <String, int>{};
  var maxAssigned = 0;
  int speakerIdFor(Object? raw) {
    final label = raw?.toString().trim() ?? '';
    final existing = speakerIds[label];
    if (existing != null) return existing;
    final trailing = RegExp(r'(\d+)\s*$').firstMatch(label);
    final int id;
    if (trailing != null) {
      id = int.parse(trailing.group(1)!);
    } else {
      id = maxAssigned + 1;
    }
    speakerIds[label] = id;
    if (id > maxAssigned) maxAssigned = id;
    return id;
  }

  final segments = <TranscriptSegment>[];
  for (final entry in decoded) {
    if (entry is! Map) continue;
    final text = (entry['text'] as String? ?? '').trim();
    if (text.isEmpty) continue;
    final startSeconds = _timestampSeconds(entry['start']);
    final endSeconds = _timestampSeconds(entry['end']);
    if (startSeconds == null || endSeconds == null) continue;
    segments.add(TranscriptSegment(
      text: text,
      speakerId: speakerIdFor(entry['speaker']),
      startTime: startSeconds,
      endTime: endSeconds < startSeconds ? startSeconds : endSeconds,
      isUser: false,
    ));
  }
  segments.sort((a, b) => a.startTime.compareTo(b.startTime));
  return segments;
}

/// A timestamp as a number of seconds, or an `m:ss` / `h:mm:ss`
/// string, or a plain seconds string. Anything else is null and the
/// caller drops the segment — a segment without a place in time is
/// worse than no segment.
double? _timestampSeconds(Object? raw) {
  if (raw is num) return raw.toDouble();
  if (raw is! String) return null;
  final text = raw.trim();
  if (text.isEmpty) return null;
  final plain = double.tryParse(text);
  if (plain != null) return plain;
  final parts = text.split(':');
  if (parts.length < 2 || parts.length > 3) return null;
  var total = 0.0;
  for (final part in parts) {
    final value = double.tryParse(part.trim());
    if (value == null) return null;
    total = total * 60 + value;
  }
  return total;
}
