import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:libreomi/audio/wav.dart';
import 'package:libreomi/transcription/gemini_api.dart';
import 'package:libreomi/transcription/gemini_batch_transcriber.dart';
import 'package:libreomi/transcription/gemini_transcriber.dart';

/// A scripted fake of the Gemini endpoints both transcribers use.
/// Records an event for every request in [events], so tests can assert
/// the egress log line was written *before* the first byte left.
MockClient fakeGemini(List<String> events, {required String replyText}) {
  return MockClient((request) async {
    final path = request.url.path;
    if (path == '/upload/v1beta/files') {
      events.add('http:upload-start');
      return http.Response('', 200, headers: {
        'x-goog-upload-url': 'https://uploads.example/session-1',
      });
    }
    if (request.url.host == 'uploads.example') {
      events.add('http:upload-bytes');
      return http.Response(
        jsonEncode({
          'file': {
            'name': 'files/abc',
            'uri': 'https://example/files/abc',
            'mime_type': 'audio/wav',
            'state': 'ACTIVE',
          },
        }),
        200,
      );
    }
    if (path.endsWith(':generateContent')) {
      events.add('http:generate');
      return http.Response(
        jsonEncode({
          'candidates': [
            {
              'content': {
                'parts': [
                  {'text': replyText},
                ],
              },
            },
          ],
        }),
        200,
      );
    }
    if (path.endsWith(':batchGenerateContent')) {
      events.add('http:batch-create');
      return http.Response(jsonEncode({'name': 'batches/xyz'}), 200);
    }
    if (path == '/v1beta/batches/xyz') {
      events.add('http:batch-poll');
      return http.Response(
        jsonEncode({
          'name': 'batches/xyz',
          'done': true,
          'response': {
            'inlinedResponses': {
              'inlinedResponses': [
                {
                  'metadata': {'key': 'transcript'},
                  'response': {
                    'candidates': [
                      {
                        'content': {
                          'parts': [
                            {'text': replyText},
                          ],
                        },
                      },
                    ],
                  },
                },
              ],
            },
          },
        }),
        200,
      );
    }
    return http.Response('unexpected ${request.url}', 404);
  });
}

GeminiApiClient apiFor(MockClient handler) => GeminiApiClient(
      apiKey: 'test-key',
      client: handler,
      sleeper: (_) async {},
      batchPollAttempts: 3,
    );

Future<File> wavFileOf(double seconds) async {
  final frames = (seconds * 16000).round();
  final pcm = Uint8List(frames * 2);
  final data = ByteData.sublistView(pcm);
  for (var i = 0; i < frames; i++) {
    data.setInt16(i * 2, 1000, Endian.little);
  }
  final dir = await Directory.systemTemp.createTemp('gemini_transcriber');
  final file = File('${dir.path}/audio.wav');
  await file.writeAsBytes(buildWav(pcm));
  return file;
}

void main() {
  const reply =
      '[{"speaker": "Speaker 1", "start": 0.5, "end": 1.5, '
      '"text": "Hello."}, '
      '{"speaker": "Speaker 2", "start": 1.5, "end": 2.0, '
      '"text": "Hi."}]';

  group('GeminiTranscriber', () {
    test('transcribes a whole file into the one output shape', () async {
      final events = <String>[];
      final transcriber = GeminiTranscriber(
        apiKey: 'test-key',
        api: apiFor(fakeGemini(events, replyText: reply)),
      );
      final segments = await transcriber.transcribe(await wavFileOf(3));
      expect(segments, hasLength(2));
      expect(segments.first.text, 'Hello.');
      expect(segments.first.speakerId, 1);
      expect(segments.last.speakerId, 2);
      // Output-shape conformance: the segments serialize with the keys
      // every other backend's segments serialize with.
      expect(segments.first.toJson().keys,
          containsAll(['text', 'speaker_id', 'start', 'end', 'is_user']));
    });

    test('the egress log call lands before the first upload', () async {
      final events = <String>[];
      final transcriber = GeminiTranscriber(
        apiKey: 'test-key',
        api: apiFor(fakeGemini(events, replyText: reply)),
        onBeforeSend: (
            {required destination,
            required kind,
            required byteCount,
            note}) async {
          events.add('log:$destination:$kind:$byteCount');
        },
      );
      await transcriber.transcribe(await wavFileOf(3));
      expect(events.first, startsWith('log:gemini-transcribe:audio:'));
      expect(events.indexOf('http:upload-start'),
          greaterThan(events.indexOf(events.first)));
    });

    test('a throwing egress logger aborts before any send', () async {
      final events = <String>[];
      final transcriber = GeminiTranscriber(
        apiKey: 'test-key',
        api: apiFor(fakeGemini(events, replyText: reply)),
        onBeforeSend: (
            {required destination,
            required kind,
            required byteCount,
            note}) async {
          throw StateError('log write failed');
        },
      );
      await expectLater(
        transcriber.transcribe(await wavFileOf(3)),
        throwsStateError,
      );
      expect(events.where((e) => e.startsWith('http:')), isEmpty);
    });

    test('long audio is chunked and stitched on chunk offsets', () async {
      final events = <String>[];
      final transcriber = GeminiTranscriber(
        apiKey: 'test-key',
        api: apiFor(fakeGemini(events, replyText: reply)),
        maxChunkSeconds: 2,
      );
      // 3 s of constant tone, cap 2 s: chunks [0,2] and [2,3]; the fake
      // answers the same segment times for each, so the second copy
      // must come back shifted by the chunk's start.
      final segments = await transcriber.transcribe(await wavFileOf(3));
      expect(segments, hasLength(4));
      expect(segments.map((s) => s.startTime), [0.5, 1.5, 2.5, 3.5]);
      expect(events.where((e) => e == 'http:upload-start'), hasLength(2));
    });

    test('a no-speech answer is an error, not an empty transcript',
        () async {
      final transcriber = GeminiTranscriber(
        apiKey: 'test-key',
        api: apiFor(fakeGemini(<String>[], replyText: '[]')),
      );
      await expectLater(
        transcriber.transcribe(await wavFileOf(3)),
        throwsStateError,
      );
    });
  });

  group('GeminiBatchTranscriber', () {
    test('uploads whole, creates one job, returns its segments',
        () async {
      final events = <String>[];
      final transcriber = GeminiBatchTranscriber(
        apiKey: 'test-key',
        api: apiFor(fakeGemini(events, replyText: reply)),
      );
      final segments = await transcriber.transcribe(await wavFileOf(3));
      expect(segments, hasLength(2));
      expect(segments.first.speakerId, 1);
      expect(events.where((e) => e == 'http:batch-create'), hasLength(1));
    });

    test('the egress log call lands before the upload', () async {
      final events = <String>[];
      final transcriber = GeminiBatchTranscriber(
        apiKey: 'test-key',
        api: apiFor(fakeGemini(events, replyText: reply)),
        onBeforeSend: (
            {required destination,
            required kind,
            required byteCount,
            note}) async {
          events.add('log:$destination');
        },
      );
      await transcriber.transcribe(await wavFileOf(3));
      expect(events.first, 'log:gemini-batch');
    });
  });
}
