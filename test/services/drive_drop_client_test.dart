import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:libreomi/services/drive_drop_client.dart';

/// The REST half of [GoogleDriveDropClient], driven with a fixed
/// authorization header and a mock HTTP client: the request shapes
/// (queries, multipart body, replace-by-name) are testable here even
/// though the sign-in half is not — that half is the first-live-check
/// item documented on the client itself.
void main() {
  GoogleDriveDropClient clientWith(MockClient mock) => GoogleDriveDropClient(
        headersProvider: ({required bool promptIfNecessary}) async =>
            {'Authorization': 'Bearer test-token'},
        httpClient: mock,
      );

  test('upload creates a multipart file in the folder when absent',
      () async {
    final requests = <http.Request>[];
    final client = clientWith(MockClient((request) async {
      requests.add(request);
      if (request.method == 'GET') {
        return http.Response(jsonEncode({'files': []}), 200);
      }
      return http.Response(jsonEncode({'id': 'new-id'}), 200);
    }));

    final ref = await client.upload(
      folderId: 'folder-1',
      name: 'rec.age',
      bytes: [1, 2, 3],
      contentType: 'application/octet-stream',
    );

    expect(ref.id, 'new-id');
    final post = requests.singleWhere((r) => r.method == 'POST');
    expect(post.url.queryParameters['uploadType'], 'multipart');
    final body = post.body;
    expect(body, contains('"name":"rec.age"'));
    expect(body, contains('"parents":["folder-1"]'));
  });

  test('upload replaces by name instead of duplicating', () async {
    final requests = <http.Request>[];
    final client = clientWith(MockClient((request) async {
      requests.add(request);
      if (request.method == 'GET') {
        return http.Response(
          jsonEncode({
            'files': [
              {'id': 'existing-id', 'name': 'rec.age', 'size': '3'},
            ],
          }),
          200,
        );
      }
      return http.Response('', 200);
    }));

    final ref = await client.upload(
      folderId: 'folder-1',
      name: 'rec.age',
      bytes: [4, 5],
    );

    expect(ref.id, 'existing-id');
    final patch = requests.singleWhere((r) => r.method == 'PATCH');
    expect(patch.url.path, contains('existing-id'));
    expect(patch.url.queryParameters['uploadType'], 'media');
    expect(patch.bodyBytes, [4, 5]);
  });

  test('listByPrefix scopes the query to the folder and prefix',
      () async {
    late Uri seen;
    final client = clientWith(MockClient((request) async {
      seen = request.url;
      return http.Response(
        jsonEncode({
          'files': [
            {'id': 'f1', 'name': 'rec.result.json', 'size': '42'},
          ],
        }),
        200,
      );
    }));

    final files = await client.listByPrefix('folder-9', 'rec.');

    expect(files.single.id, 'f1');
    expect(files.single.sizeBytes, 42);
    final q = seen.queryParameters['q']!;
    expect(q, contains("'folder-9' in parents"));
    expect(q, contains("name contains 'rec.'"));
  });

  test('download returns bytes; a missing file is a drop exception',
      () async {
    final ok = clientWith(MockClient((request) async {
      expect(request.url.queryParameters['alt'], 'media');
      return http.Response.bytes([9, 8, 7], 200);
    }));
    expect(await ok.download('f1'), Uint8List.fromList([9, 8, 7]));

    final missing = clientWith(MockClient((request) async {
      return http.Response('nope', 404);
    }));
    await expectLater(
      missing.download('gone'),
      throwsA(isA<DriveDropException>()),
    );
  });

  test('delete tolerates an already-gone file', () async {
    final client = clientWith(MockClient((request) async {
      return http.Response('', 404);
    }));
    await client.delete('gone');
  });

  test('ensureHomeFolders finds by name and creates what is missing',
      () async {
    final created = <String>[];
    final client = clientWith(MockClient((request) async {
      if (request.method == 'GET') {
        final q = request.url.queryParameters['q']!;
        if (q.contains(driveDropFolderName)) {
          return http.Response(
            jsonEncode({
              'files': [
                {'id': 'drop-id', 'name': driveDropFolderName},
              ],
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'files': []}), 200);
      }
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      created.add(body['name'] as String);
      return http.Response(jsonEncode({'id': 'results-id'}), 200);
    }));

    final folders = await client.ensureHomeFolders();

    expect(folders.dropFolderId, 'drop-id');
    expect(folders.resultsFolderId, 'results-id');
    expect(created, [driveResultsFolderName]);
  });

  test('a Drive error surfaces as a DriveDropException with the '
      'operation named', () async {
    final client = clientWith(MockClient((request) async {
      return http.Response('quota', 403);
    }));
    await expectLater(
      client.listByPrefix('folder-1', 'x'),
      throwsA(
        isA<DriveDropException>().having(
          (e) => e.message,
          'message',
          contains('403'),
        ),
      ),
    );
  });
}
