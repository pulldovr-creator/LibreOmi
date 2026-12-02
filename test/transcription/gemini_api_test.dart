import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:libreomi/transcription/gemini_api.dart';

/// The Gemini API contract as `gemini_api.dart` believes it, exercised
/// through a fake HTTP layer. These tests pin the adapter's reading of
/// the published shapes; the first live call is what verifies them
/// against Google (see the Phase 2 notes).
void main() {
  GeminiApiClient clientWith(MockClient handler) => GeminiApiClient(
        apiKey: 'test-key',
        client: handler,
        sleeper: (_) async {},
        filePollAttempts: 3,
      );

  group('uploadFile + awaitFileActive', () {
    test('runs the resumable handshake and polls to ACTIVE', () async {
      final requests = <http.BaseRequest>[];
      final client = clientWith(MockClient((request) async {
        requests.add(request);
        if (request.url.path == '/upload/v1beta/files') {
          return http.Response('', 200, headers: {
            'x-goog-upload-url': 'https://uploads.example/session-1',
          });
        }
        if (request.url.host == 'uploads.example') {
          return http.Response(
            jsonEncode({
              'file': {
                'name': 'files/abc',
                'uri': 'https://generativelanguage.googleapis.com/v1beta/files/abc',
                'mime_type': 'audio/wav',
                'state': 'PROCESSING',
              },
            }),
            200,
          );
        }
        if (request.url.path == '/v1beta/files/abc') {
          return http.Response(
            jsonEncode({
              'name': 'files/abc',
              'uri': 'https://generativelanguage.googleapis.com/v1beta/files/abc',
              'mime_type': 'audio/wav',
              'state': 'ACTIVE',
            }),
            200,
          );
        }
        return http.Response('unexpected ${request.url}', 404);
      }));

      final uploaded = await client.uploadFile(
        [1, 2, 3],
        mimeType: 'audio/wav',
        displayName: 'recording r1',
      );
      expect(uploaded.name, 'files/abc');
      expect(uploaded.isActive, isFalse);

      final active = await client.awaitFileActive(uploaded);
      expect(active.isActive, isTrue);

      final start = requests.first;
      expect(start.headers['x-goog-api-key'], 'test-key');
      expect(start.headers['X-Goog-Upload-Protocol'], 'resumable');
      expect(start.headers['X-Goog-Upload-Header-Content-Length'], '3');
      final upload = requests[1];
      expect(upload.headers['X-Goog-Upload-Command'], 'upload, finalize');
    });

    test('a FAILED file state is an error, not an endless poll', () async {
      final client = clientWith(MockClient((request) async {
        return http.Response(
          jsonEncode({
            'name': 'files/abc',
            'uri': 'https://example/files/abc',
            'state': 'FAILED',
          }),
          200,
        );
      }));
      final file = GeminiFileRef(
        name: 'files/abc',
        uri: 'https://example/files/abc',
        mimeType: 'audio/wav',
        state: 'PROCESSING',
      );
      await expectLater(
        client.awaitFileActive(file),
        throwsA(isA<GeminiApiException>()),
      );
    });

    test('a non-2xx start is a GeminiApiException with the status',
        () async {
      final client = clientWith(MockClient((request) async {
        return http.Response('bad key', 401);
      }));
      await expectLater(
        client.uploadFile([1], mimeType: 'audio/wav', displayName: 'x'),
        throwsA(isA<GeminiApiException>()
            .having((e) => e.statusCode, 'statusCode', 401)
            .having((e) => e.isRetryable, 'isRetryable', isFalse)),
      );
    });
  });

  group('generateContent', () {
    test('returns the candidate text and addresses the model', () async {
      late Uri seenUrl;
      late Map<String, dynamic> seenBody;
      final client = clientWith(MockClient((request) async {
        seenUrl = request.url;
        seenBody = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {'text': '[{"speaker": "Speaker 1", '},
                    {'text': '"start": 0, "end": 1, "text": "Hi"}]'},
                  ],
                },
              },
            ],
          }),
          200,
        );
      }));

      final text = await client.generateContent(
        model: 'gemini-test',
        parts: [
          GeminiApiClient.filePart(const GeminiFileRef(
            name: 'files/abc',
            uri: 'https://example/files/abc',
            mimeType: 'audio/wav',
            state: 'ACTIVE',
          )),
          GeminiApiClient.textPart('Transcribe.'),
        ],
      );
      expect(text, contains('"speaker": "Speaker 1"'));
      expect(seenUrl.path, '/v1beta/models/gemini-test:generateContent');
      final parts =
          (seenBody['contents'] as List).single['parts'] as List;
      expect(parts.first['file_data']['file_uri'],
          'https://example/files/abc');
      expect(parts.last['text'], 'Transcribe.');
    });

    test('a response with no candidate text is an error', () async {
      final client = clientWith(MockClient((request) async {
        return http.Response(jsonEncode({'candidates': []}), 200);
      }));
      await expectLater(
        client.generateContent(model: 'm', parts: const []),
        throwsA(isA<GeminiApiException>()),
      );
    });
  });

  group('batch jobs', () {
    test('create returns the operation name; poll reads the result',
        () async {
      var polls = 0;
      final client = clientWith(MockClient((request) async {
        if (request.url.path.endsWith(':batchGenerateContent')) {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          final batch = body['batch'] as Map<String, dynamic>;
          final requests = (batch['input_config']['requests']['requests']
              as List);
          expect(requests.single['metadata']['key'], 'transcript');
          return http.Response(jsonEncode({'name': 'batches/xyz'}), 200);
        }
        if (request.url.path == '/v1beta/batches/xyz') {
          polls++;
          if (polls == 1) {
            return http.Response(jsonEncode({'name': 'batches/xyz'}), 200);
          }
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
                                {'text': '[]'},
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
      }));

      final name = await client.createBatchJob(
        model: 'gemini-batch-test',
        displayName: 'recording r1',
        request: {
          'contents': [
            {
              'parts': [
                {'text': 'Transcribe.'},
              ],
            },
          ],
        },
      );
      expect(name, 'batches/xyz');

      final pending = await client.pollBatchJob(name);
      expect(pending.done, isFalse);

      final finished = await client.pollBatchJob(name);
      expect(finished.done, isTrue);
      expect(finished.responseText, '[]');
      expect(finished.errorMessage, isNull);
    });

    test('a failed job surfaces its error message', () async {
      final client = clientWith(MockClient((request) async {
        return http.Response(
          jsonEncode({
            'name': 'batches/xyz',
            'done': true,
            'error': {'message': 'quota exhausted', 'code': 8},
          }),
          200,
        );
      }));
      final result = await client.pollBatchJob('batches/xyz');
      expect(result.done, isTrue);
      expect(result.errorMessage, contains('quota exhausted'));
    });
  });
}
