/// The Gemini API's HTTP shapes, isolated in one adapter (Phase 2).
///
/// Everything this app believes about Google's REST API lives here and
/// nowhere else: the Files API's resumable upload, `generateContent`,
/// and the Batch API's job create/poll. The two Gemini transcribers
/// consume this client and never build a URL or parse a response
/// envelope themselves, so the first live call's surprises — this code
/// is written against the published API contract and exercised only
/// through fakes — have exactly one place to be corrected.
///
/// This file has no Flutter dependencies (beyond `dart:` libraries and
/// `package:http`) so it can be unit tested with `MockClient`.
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

/// A failure talking to the Gemini API: an HTTP error status, or a
/// response whose shape was not the one the contract promises.
class GeminiApiException implements Exception {
  GeminiApiException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  /// Whether another attempt later is worth making: rate limits and
  /// server errors, yes; auth and request errors, no. Mirrors the
  /// finalization queue's classification of its own HTTP failures.
  bool get isRetryable {
    final code = statusCode;
    if (code == null) return false;
    return code == 429 || (code >= 500 && code <= 599);
  }

  @override
  String toString() => 'GeminiApiException: $message';
}

/// Longest prefix of a failed response body quoted in an error message:
/// enough to diagnose, never the whole payload.
const _maxErrorBodyLength = 200;

String _truncate(String body) => body.length > _maxErrorBodyLength
    ? '${body.substring(0, _maxErrorBodyLength)}…'
    : body;

/// A file held by the Gemini Files API.
class GeminiFileRef {
  const GeminiFileRef({
    required this.name,
    required this.uri,
    required this.mimeType,
    required this.state,
  });

  /// The API-side name, `files/<id>` — the path polls address it by.
  final String name;

  /// The URI a `generateContent` file part references.
  final String uri;

  final String mimeType;

  /// `PROCESSING`, `ACTIVE` or `FAILED`, in the API's own vocabulary.
  final String state;

  bool get isActive => state == 'ACTIVE';
  bool get isFailed => state == 'FAILED';

  factory GeminiFileRef.fromJson(Map<String, dynamic> json) {
    final name = json['name'];
    final uri = json['uri'];
    if (name is! String || uri is! String) {
      throw GeminiApiException(
        'Gemini file object had no name/uri: ${_truncate(jsonEncode(json))}',
      );
    }
    return GeminiFileRef(
      name: name,
      uri: uri,
      mimeType: json['mime_type'] as String? ?? '',
      state: json['state'] as String? ?? '',
    );
  }
}

/// The state of one Batch API job, as [GeminiApiClient.pollBatchJob]
/// reads it.
class GeminiBatchResult {
  const GeminiBatchResult({
    required this.done,
    this.responseText,
    this.errorMessage,
  });

  final bool done;

  /// The generateContent response's text for the job's request, once
  /// [done] and successful.
  final String? responseText;

  /// Why the job failed, once [done] and unsuccessful.
  final String? errorMessage;
}

/// Waits between polls. Injected so tests never wait in real time.
typedef GeminiSleeper = Future<void> Function(Duration duration);

Future<void> _realSleep(Duration duration) => Future<void>.delayed(duration);

/// The one client for the Gemini API. Built per transcription pass by
/// the transcribers: it holds an HTTP client and the user's key, and
/// neither should outlive the pass.
class GeminiApiClient {
  GeminiApiClient({
    required this.apiKey,
    http.Client? client,
    this.baseUrl = 'https://generativelanguage.googleapis.com',
    GeminiSleeper sleeper = _realSleep,
    this.filePollInterval = const Duration(seconds: 2),
    this.filePollAttempts = 30,
    this.batchPollInterval = const Duration(seconds: 15),
    this.batchPollAttempts = 96,
  })  : _client = client ?? http.Client(),
        _ownsClient = client == null,
        _sleeper = sleeper;

  final String apiKey;
  final http.Client _client;
  final bool _ownsClient;
  final String baseUrl;
  final GeminiSleeper _sleeper;

  /// How long to wait between Files API state polls, and how many polls
  /// before an upload that never activates is a failure. The defaults
  /// give a file a minute to become usable.
  final Duration filePollInterval;
  final int filePollAttempts;

  /// How long to wait between Batch API job polls, and how many before
  /// the job is a failure. The defaults span a day in coarse steps —
  /// the Batch API's own turnaround promise is "up to 24 h" — but a
  /// drain pass never actually waits this out: [pollBatchJob] is one
  /// poll, and the *caller* decides whether to poll again later. These
  /// values bound [awaitBatchJob] for callers that do wait.
  final Duration batchPollInterval;
  final int batchPollAttempts;

  void close() {
    if (_ownsClient) _client.close();
  }

  Map<String, String> get _headers => {
        'x-goog-api-key': apiKey,
        'Content-Type': 'application/json',
      };

  /// Uploads [bytes] to the Files API and returns the file's reference.
  ///
  /// The resumable protocol: a start request names the file and its
  /// size, the API answers with a one-shot upload URL, and the bytes go
  /// to that URL with the finalize command. The returned file is
  /// usually still `PROCESSING`; [awaitFileActive] is the poll that
  /// waits for it to become usable.
  Future<GeminiFileRef> uploadFile(
    List<int> bytes, {
    required String mimeType,
    required String displayName,
  }) async {
    final start = await _client.post(
      Uri.parse('$baseUrl/upload/v1beta/files'),
      headers: {
        ..._headers,
        'X-Goog-Upload-Protocol': 'resumable',
        'X-Goog-Upload-Command': 'start',
        'X-Goog-Upload-Header-Content-Length': '${bytes.length}',
        'X-Goog-Upload-Header-Content-Type': mimeType,
      },
      body: jsonEncode({
        'file': {'display_name': displayName},
      }),
    );
    _requireSuccess(start, 'Gemini upload start');
    final uploadUrl = start.headers['x-goog-upload-url'];
    if (uploadUrl == null || uploadUrl.isEmpty) {
      throw GeminiApiException(
        'Gemini upload start returned no upload URL',
      );
    }

    final uploaded = await _client.post(
      Uri.parse(uploadUrl),
      headers: {
        'Content-Length': '${bytes.length}',
        'X-Goog-Upload-Offset': '0',
        'X-Goog-Upload-Command': 'upload, finalize',
      },
      body: bytes,
    );
    _requireSuccess(uploaded, 'Gemini upload');
    final file = _decodeObject(uploaded.body, 'Gemini upload')['file'];
    if (file is! Map<String, dynamic>) {
      throw GeminiApiException(
        'Gemini upload response had no file object: '
        '${_truncate(uploaded.body)}',
      );
    }
    return GeminiFileRef.fromJson(file);
  }

  /// Polls [file] until the API calls it `ACTIVE`. A file that lands in
  /// `FAILED`, or is still not active after [filePollAttempts] polls,
  /// throws — an unusable upload is a failed transcription, not a wait
  /// with no end.
  Future<GeminiFileRef> awaitFileActive(GeminiFileRef file) async {
    var current = file;
    for (var attempt = 0; attempt < filePollAttempts; attempt++) {
      if (current.isActive) return current;
      if (current.isFailed) {
        throw GeminiApiException(
          'Gemini file ${file.name} failed to process',
        );
      }
      await _sleeper(filePollInterval);
      final response = await _client.get(
        Uri.parse('$baseUrl/v1beta/${current.name}'),
        headers: _headers,
      );
      _requireSuccess(response, 'Gemini file poll');
      current = GeminiFileRef.fromJson(
        _decodeObject(response.body, 'Gemini file poll'),
      );
    }
    throw GeminiApiException(
      'Gemini file ${file.name} did not become active in time',
    );
  }

  /// One `generateContent` call against [model], returning the response
  /// text (the candidates' text parts concatenated). [parts] are raw
  /// API part objects; [filePart] and [textPart] build the two kinds
  /// this app sends.
  Future<String> generateContent({
    required String model,
    required List<Map<String, Object?>> parts,
  }) async {
    final response = await _client.post(
      Uri.parse('$baseUrl/v1beta/models/$model:generateContent'),
      headers: _headers,
      body: jsonEncode({
        'contents': [
          {'parts': parts},
        ],
      }),
    );
    _requireSuccess(response, 'Gemini generateContent');
    return textFromGenerateContentResponse(
      _decodeObject(response.body, 'Gemini generateContent'),
    );
  }

  /// A content part referencing an uploaded file.
  static Map<String, Object?> filePart(GeminiFileRef file) => {
        'file_data': {'mime_type': file.mimeType, 'file_uri': file.uri},
      };

  /// A content part carrying literal text (the prompt).
  static Map<String, Object?> textPart(String text) => {'text': text};

  /// Creates a Batch API job holding one request — one recording is one
  /// job in this app, so the job's result is unambiguous — and returns
  /// the operation name to poll. [request] is a `generateContent`
  /// request body (`contents`, and any generation config), built by the
  /// caller from the same part builders [generateContent] uses.
  Future<String> createBatchJob({
    required String model,
    required String displayName,
    required Map<String, Object?> request,
    String requestKey = 'transcript',
  }) async {
    final response = await _client.post(
      Uri.parse('$baseUrl/v1beta/models/$model:batchGenerateContent'),
      headers: _headers,
      body: jsonEncode({
        'batch': {
          'display_name': displayName,
          'input_config': {
            'requests': {
              'requests': [
                {
                  'request': request,
                  'metadata': {'key': requestKey},
                },
              ],
            },
          },
        },
      }),
    );
    _requireSuccess(response, 'Gemini batch create');
    final name =
        _decodeObject(response.body, 'Gemini batch create')['name'];
    if (name is! String || name.isEmpty) {
      throw GeminiApiException(
        'Gemini batch create returned no operation name: '
        '${_truncate(response.body)}',
      );
    }
    return name;
  }

  /// One poll of the batch job named [operationName]. Not done is a
  /// normal answer, not an error: the batch route's caller decides how
  /// long a job may run (the API promises up to 24 h) and polls again
  /// on a later drain rather than holding this one open.
  Future<GeminiBatchResult> pollBatchJob(
    String operationName, {
    String requestKey = 'transcript',
  }) async {
    final response = await _client.get(
      Uri.parse('$baseUrl/v1beta/$operationName'),
      headers: _headers,
    );
    _requireSuccess(response, 'Gemini batch poll');
    final operation = _decodeObject(response.body, 'Gemini batch poll');
    if (operation['done'] != true) {
      return const GeminiBatchResult(done: false);
    }
    final error = operation['error'];
    if (error is Map) {
      return GeminiBatchResult(
        done: true,
        errorMessage: 'Gemini batch job failed: '
            '${error['message'] ?? _truncate(jsonEncode(error))}',
      );
    }
    final responseBody = operation['response'];
    if (responseBody is! Map<String, dynamic>) {
      throw GeminiApiException(
        'Gemini batch job finished with no response: '
        '${_truncate(response.body)}',
      );
    }
    final inlined = responseBody['inlinedResponses'];
    final responses =
        inlined is Map ? inlined['inlinedResponses'] : null;
    if (responses is! List) {
      throw GeminiApiException(
        'Gemini batch response had no inlined responses: '
        '${_truncate(response.body)}',
      );
    }
    for (final entry in responses) {
      if (entry is! Map) continue;
      final metadata = entry['metadata'];
      if (metadata is Map && metadata['key'] != requestKey) continue;
      final entryError = entry['error'];
      if (entryError is Map) {
        return GeminiBatchResult(
          done: true,
          errorMessage: 'Gemini batch request failed: '
              '${entryError['message'] ?? _truncate(jsonEncode(entryError))}',
        );
      }
      final entryResponse = entry['response'];
      if (entryResponse is Map<String, dynamic>) {
        return GeminiBatchResult(
          done: true,
          responseText: textFromGenerateContentResponse(entryResponse),
        );
      }
    }
    throw GeminiApiException(
      'Gemini batch response had no entry for key "$requestKey": '
      '${_truncate(response.body)}',
    );
  }

  /// Polls [pollBatchJob] until the job is done, waiting
  /// [batchPollInterval] between polls and giving up after
  /// [batchPollAttempts]. Offered for completeness; the batch
  /// transcriber polls once per drain pass instead (see its doc).
  Future<GeminiBatchResult> awaitBatchJob(
    String operationName, {
    String requestKey = 'transcript',
  }) async {
    for (var attempt = 0; attempt < batchPollAttempts; attempt++) {
      final result =
          await pollBatchJob(operationName, requestKey: requestKey);
      if (result.done) return result;
      await _sleeper(batchPollInterval);
    }
    throw GeminiApiException(
      'Gemini batch job $operationName did not finish in time',
    );
  }

  /// The text of a `generateContent` response: the first candidate's
  /// text parts, concatenated. A response with no candidate text — a
  /// safety block, an empty completion — is an error, not an empty
  /// transcript: the importer downstream deletes audio on success, so
  /// "the model said nothing" and "there was no speech" must not look
  /// the same. (No speech is a transcript that parses to no segments,
  /// which the transcribers report in their own words.)
  static String textFromGenerateContentResponse(
    Map<String, dynamic> json,
  ) {
    final candidates = json['candidates'];
    if (candidates is List && candidates.isNotEmpty) {
      final first = candidates.first;
      if (first is Map) {
        final content = first['content'];
        if (content is Map) {
          final parts = content['parts'];
          if (parts is List) {
            final text = StringBuffer();
            for (final part in parts) {
              if (part is Map && part['text'] is String) {
                text.write(part['text']);
              }
            }
            if (text.isNotEmpty) return text.toString();
          }
        }
      }
    }
    throw GeminiApiException(
      'Gemini response had no candidate text: '
      '${_truncate(jsonEncode(json))}',
    );
  }

  void _requireSuccess(http.Response response, String what) {
    if (response.statusCode >= 200 && response.statusCode < 300) return;
    throw GeminiApiException(
      '$what failed with status ${response.statusCode}: '
      '${_truncate(response.body)}',
      statusCode: response.statusCode,
    );
  }

  Map<String, dynamic> _decodeObject(String body, String what) {
    final dynamic decoded;
    try {
      decoded = jsonDecode(body);
    } catch (e) {
      throw GeminiApiException(
        '$what response was not JSON: ${_truncate(body)}',
      );
    }
    if (decoded is! Map<String, dynamic>) {
      throw GeminiApiException(
        '$what response was not a JSON object: ${_truncate(body)}',
      );
    }
    return decoded;
  }
}

/// The send a Gemini transcriber is about to make, reported to the
/// egress log *before* it happens (design principle 2: if the log
/// cannot be written, the send does not happen — a logger that throws
/// aborts the transcription, by design).
///
/// The transcriber fills in what it knows — where the bytes are going,
/// what they are, how many — and the router's factory binds the
/// recording's id into the closure it hands over, so the log row names
/// the recording without the transcriber ever seeing it.
typedef GeminiSendLogger = Future<void> Function({
  required String destination,
  required String kind,
  required int byteCount,
  String? note,
});
