import 'package:flutter_test/flutter_test.dart';
import 'package:libreomi/transcription/gemini_segments.dart';

void main() {
  group('parseGeminiSegments', () {
    test('parses the contract shape into the one output shape', () {
      final segments = parseGeminiSegments('''
[
  {"speaker": "Speaker 1", "start": 0.0, "end": 2.5, "text": "Hello."},
  {"speaker": "Speaker 2", "start": 2.5, "end": 4.0, "text": "Hi there."}
]
''');
      expect(segments, hasLength(2));
      expect(segments[0].text, 'Hello.');
      expect(segments[0].speakerId, 1);
      expect(segments[0].startTime, 0.0);
      expect(segments[0].endTime, 2.5);
      expect(segments[1].speakerId, 2);
      // The one output shape: JSON round-trips through TranscriptSegment.
      final json = segments.map((s) => s.toJson()).toList();
      expect(json[0]['speaker_id'], 1);
      expect(json[0]['text'], 'Hello.');
      expect(json[0]['start'], 0.0);
      expect(json[0]['end'], 2.5);
    });

    test('accepts fenced and prose-wrapped answers', () {
      final segments = parseGeminiSegments(
        'Here is the transcript:\n```json\n'
        '[{"speaker": "Speaker 1", "start": 0, "end": 1, "text": "Hi"}]\n'
        '```\nDone.',
      );
      expect(segments.single.text, 'Hi');
    });

    test('accepts m:ss timestamps', () {
      final segments = parseGeminiSegments(
        '[{"speaker": "Speaker 1", "start": "1:05", "end": "1:07.5", '
        '"text": "Later."}]',
      );
      expect(segments.single.startTime, 65.0);
      expect(segments.single.endTime, 67.5);
    });

    test('sorts by start and drops entries without usable text', () {
      final segments = parseGeminiSegments('''
[
  {"speaker": "Speaker 1", "start": 10, "end": 12, "text": "Second."},
  {"speaker": "Speaker 1", "start": 0, "end": 2, "text": "  "},
  {"speaker": "Speaker 1", "start": 1, "end": 3, "text": "First."}
]
''');
      expect(segments.map((s) => s.text), ['First.', 'Second.']);
    });

    test('unnumbered labels are numbered in first-seen order', () {
      final segments = parseGeminiSegments('''
[
  {"speaker": "Alice", "start": 0, "end": 1, "text": "A"},
  {"speaker": "Bob", "start": 1, "end": 2, "text": "B"},
  {"speaker": "Alice", "start": 2, "end": 3, "text": "A again"}
]
''');
      expect(segments.map((s) => s.speakerId), [1, 2, 1]);
    });

    test('an empty array is a valid no-speech answer', () {
      expect(parseGeminiSegments('[]'), isEmpty);
    });

    test('no JSON array at all is a FormatException', () {
      expect(
        () => parseGeminiSegments('I could not transcribe this.'),
        throwsFormatException,
      );
    });
  });
}
