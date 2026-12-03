/// The Drive drop transport (Phase 3): every byte the home route
/// moves through Google Drive goes through this one adapter.
///
/// Drive here is a mailbox, not a processor (CUSTOM-CLIENT-DESIGN §3):
/// the app uploads encrypted audio to a drop folder, the home rig
/// pulls it, transcribes it, and writes results to a results folder
/// the app polls. The adapter is deliberately small — upload, list,
/// download, delete, and the one-time folder setup — so the home
/// coordinator above it can be tested against a fake with no Google
/// surface involved at all.
///
/// The sign-in shape lives entirely in [GoogleDriveDropClient] and is
/// the part SPEC §7 left open: whether a personal Google account
/// accepts this app's sign-in is only decidable on Ricky's phone (see
/// that class's doc). Nothing else in the app knows a Drive URL or a
/// Google token exists.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:google_sign_in/google_sign_in.dart';
import 'package:http/http.dart' as http;

/// The Drive scope the drop asks for: files this app created or
/// opened, nothing else in the account. The drop and results folders
/// are created by the app itself (see
/// [GoogleDriveDropClient.ensureHomeFolders]), so the narrower scope
/// covers the whole mailbox pattern — and it is the scope a personal
/// account can grant without a verified OAuth consent screen for
/// restricted scopes.
const String driveFileScope = 'https://www.googleapis.com/auth/drive.file';

/// The Drive folders the home system uses, created in the account's
/// root by the setup flow. Names, not ids, because setup finds them
/// again by name if the stored ids are ever lost.
const String driveDropFolderName = 'LibreOmi Drop';
const String driveResultsFolderName = 'LibreOmi Results';

/// One file in a Drive folder, as the drop's callers need it.
class DriveFileRef {
  const DriveFileRef({required this.id, required this.name, this.sizeBytes});

  final String id;
  final String name;
  final int? sizeBytes;
}

/// A Drive drop failure with a message meant to be kept as a
/// recording's failure reason: it names the problem in user terms
/// (not authorized, folder gone) rather than an HTTP status.
class DriveDropException implements Exception {
  const DriveDropException(this.message);
  final String message;

  @override
  String toString() => 'DriveDropException: $message';
}

/// The transport the home coordinator drives. Implementations: the
/// Google one below in production, fakes in tests.
abstract class DriveDropClient {
  /// Uploads [bytes] as [name] into [folderId], replacing the file of
  /// that name if one is already there. Replace-by-name is what makes
  /// an upload retry safe: a pass that died after the bytes landed
  /// but before the phone stamped the row cannot duplicate the file
  /// on its next attempt.
  Future<DriveFileRef> upload({
    required String folderId,
    required String name,
    required List<int> bytes,
    String? contentType,
  });

  /// The files in [folderId] whose names start with [prefix], in the
  /// order Drive returns them (callers must not rely on it).
  Future<List<DriveFileRef>> listByPrefix(String folderId, String prefix);

  /// The full contents of the file [fileId].
  Future<Uint8List> download(String fileId);

  /// Deletes the file [fileId]. A file that is already gone is not an
  /// error: cleanup racing itself is a normal end state.
  Future<void> delete(String fileId);

  /// Finds the drop and results folders by name, creating whichever
  /// is missing, and returns their ids. Interactive: called from the
  /// Settings setup, where a sign-in prompt is allowed to appear.
  Future<({String dropFolderId, String resultsFolderId})> ensureHomeFolders();

  /// The interactive connect: sign-in plus the Drive scope grant,
  /// driven from Settings. Background work never calls this — a drain
  /// that finds no authorization fails the recording with a reason
  /// pointing here, rather than trying to prompt from the background.
  Future<void> connect();
}

/// Supplies the authorization headers a Drive call needs. Split out
/// so the REST half of [GoogleDriveDropClient] is testable with a
/// fixed header and a mock HTTP client, no sign-in involved.
typedef DriveHeadersProvider = Future<Map<String, String>> Function({
  required bool promptIfNecessary,
});

/// The production [DriveDropClient]: Google Sign-In (the v7
/// instance/authorizationClient API) for identity, and Drive API v3
/// REST over the app's existing `http` package for the file work.
///
/// FIRST-LIVE-CHECK items (SPEC §7's open unknown — none of this has
/// run against a real account yet):
///
/// * The app's Android OAuth client must be registered for its
///   package name and signing-certificate SHA-1 in a Google Cloud
///   project, or sign-in fails with a configuration error. That
///   registration is Ricky's console step; no code here can do it.
/// * Whether his personal account completes the `drive.file` grant
///   for this (unverified) app — Google may show an "unverified app"
///   interstitial he has to step through, or refuse outright.
/// * Background authorization: drains ask for headers without
///   prompting ([DriveHeadersProvider] with `promptIfNecessary:
///   false`). If the grant does not survive for silent use, uploads
///   fail with the not-authorized reason until he reconnects in
///   Settings — annoying, never silent, and the recording waits.
class GoogleDriveDropClient implements DriveDropClient {
  GoogleDriveDropClient({
    DriveHeadersProvider? headersProvider,
    http.Client? httpClient,
  })  : _headersProvider = headersProvider,
        _httpClient = httpClient ?? http.Client();

  final DriveHeadersProvider? _headersProvider;
  final http.Client _httpClient;

  static const String _filesEndpoint =
      'https://www.googleapis.com/drive/v3/files';
  static const String _uploadEndpoint =
      'https://www.googleapis.com/upload/drive/v3/files';

  bool _initializeStarted = false;

  /// The OAuth 2.0 **web** client ID of the Google Cloud project that
  /// holds this app's Android OAuth client (package `org.libreomi.app`,
  /// pinned-debug SHA-1 — see `android/app/build.gradle.kts`).
  /// google_sign_in requires it on Android: without it, sign-in fails
  /// with `clientConfigurationError: serverClientId must be provided`.
  /// A client ID is a public identifier, not a secret. Empty until the
  /// project owner completes the console registration; sign-in then
  /// keeps failing with that same error, which is the intended signal.
  static const String _serverClientId = '';

  // === Sign-in ===

  /// `GoogleSignIn.initialize` must run exactly once before any other
  /// call on the instance; this guards it, including against the
  /// setup button and a drain racing to be first.
  Future<void> _ensureInitialized() async {
    if (_initializeStarted) return;
    _initializeStarted = true;
    await GoogleSignIn.instance.initialize(
      serverClientId: _serverClientId.isEmpty ? null : _serverClientId,
    );
  }

  @override
  Future<void> connect() async {
    await _ensureInitialized();
    final signIn = GoogleSignIn.instance;
    final account = await signIn.authenticate(scopeHint: [driveFileScope]);
    await account.authorizationClient.authorizeScopes([driveFileScope]);
  }

  /// Authorization headers for Drive calls. Without prompting, this
  /// is the silent path: an existing sign-in and an existing grant, or
  /// a [DriveDropException] naming the Settings connect as the fix.
  Future<Map<String, String>> _googleHeaders({
    required bool promptIfNecessary,
  }) async {
    await _ensureInitialized();
    final signIn = GoogleSignIn.instance;
    GoogleSignInAccount? account;
    final lightweight = signIn.attemptLightweightAuthentication();
    if (lightweight != null) account = await lightweight;
    if (account == null && promptIfNecessary) {
      account = await signIn.authenticate(scopeHint: [driveFileScope]);
    }
    if (account == null) {
      throw const DriveDropException(
        'Google Drive is not signed in — connect it in Settings first',
      );
    }
    final headers = await account.authorizationClient.authorizationHeaders(
      [driveFileScope],
      promptIfNecessary: promptIfNecessary,
    );
    if (headers == null) {
      throw const DriveDropException(
        'Google Drive access is not authorized — reconnect it in Settings',
      );
    }
    return headers;
  }

  Future<Map<String, String>> _headers({required bool prompt}) =>
      _headersProvider?.call(promptIfNecessary: prompt) ??
      _googleHeaders(promptIfNecessary: prompt);

  // === File operations ===

  @override
  Future<DriveFileRef> upload({
    required String folderId,
    required String name,
    required List<int> bytes,
    String? contentType,
  }) async {
    final headers = await _headers(prompt: false);
    final existing = await _findByName(folderId, name, headers);
    if (existing != null) {
      final response = await _httpClient.patch(
        Uri.parse('$_uploadEndpoint/${existing.id}?uploadType=media'),
        headers: {
          ...headers,
          'Content-Type': contentType ?? 'application/octet-stream',
        },
        body: bytes,
      );
      _expectOk(response, 'replace $name in Drive');
      return existing;
    }
    const boundary = 'libreomi-drive-drop';
    final metadata = jsonEncode({
      'name': name,
      'parents': [folderId],
    });
    final body = BytesBuilder(copy: false)
      ..add(utf8.encode(
        '--$boundary\r\n'
        'Content-Type: application/json; charset=UTF-8\r\n\r\n'
        '$metadata\r\n'
        '--$boundary\r\n'
        'Content-Type: ${contentType ?? 'application/octet-stream'}\r\n\r\n',
      ))
      ..add(bytes)
      ..add(utf8.encode('\r\n--$boundary--\r\n'));
    final response = await _httpClient.post(
      Uri.parse('$_uploadEndpoint?uploadType=multipart'),
      headers: {
        ...headers,
        'Content-Type': 'multipart/related; boundary=$boundary',
      },
      body: body.toBytes(),
    );
    _expectOk(response, 'upload $name to Drive');
    final decoded = jsonDecode(response.body) as Map<String, dynamic>;
    return DriveFileRef(
      id: decoded['id'] as String,
      name: name,
      sizeBytes: bytes.length,
    );
  }

  @override
  Future<List<DriveFileRef>> listByPrefix(String folderId, String prefix) async {
    final headers = await _headers(prompt: false);
    final query = "'$folderId' in parents and trashed = false "
        "and name contains '${_escapeQueryValue(prefix)}'";
    final uri = Uri.parse(_filesEndpoint).replace(queryParameters: {
      'q': query,
      'fields': 'files(id,name,size)',
      'pageSize': '100',
    });
    final response = await _httpClient.get(uri, headers: headers);
    _expectOk(response, 'list Drive folder');
    return _parseFileList(response.body);
  }

  @override
  Future<Uint8List> download(String fileId) async {
    final headers = await _headers(prompt: false);
    final response = await _httpClient.get(
      Uri.parse('$_filesEndpoint/$fileId?alt=media'),
      headers: headers,
    );
    _expectOk(response, 'download from Drive');
    return response.bodyBytes;
  }

  @override
  Future<void> delete(String fileId) async {
    final headers = await _headers(prompt: false);
    final response = await _httpClient.delete(
      Uri.parse('$_filesEndpoint/$fileId'),
      headers: headers,
    );
    if (response.statusCode == 404) return;
    _expectOk(response, 'delete from Drive');
  }

  @override
  Future<({String dropFolderId, String resultsFolderId})>
      ensureHomeFolders() async {
    final headers = await _headers(prompt: true);
    final drop = await _ensureFolder(driveDropFolderName, headers);
    final results = await _ensureFolder(driveResultsFolderName, headers);
    return (dropFolderId: drop, resultsFolderId: results);
  }

  /// The id of the folder called [name], creating it if absent.
  /// Found-by-name is what lets setup be re-run safely after the
  /// stored ids are lost (a reinstall, a cleared preference).
  Future<String> _ensureFolder(
    String name,
    Map<String, String> headers,
  ) async {
    final query = "mimeType = 'application/vnd.google-apps.folder' "
        "and name = '${_escapeQueryValue(name)}' and trashed = false";
    final uri = Uri.parse(_filesEndpoint).replace(queryParameters: {
      'q': query,
      'fields': 'files(id,name)',
      'pageSize': '10',
    });
    final response = await _httpClient.get(uri, headers: headers);
    _expectOk(response, 'find the $name folder');
    final found = _parseFileList(response.body);
    if (found.isNotEmpty) return found.first.id;
    final created = await _httpClient.post(
      Uri.parse(_filesEndpoint),
      headers: {...headers, 'Content-Type': 'application/json'},
      body: jsonEncode({
        'name': name,
        'mimeType': 'application/vnd.google-apps.folder',
      }),
    );
    _expectOk(created, 'create the $name folder');
    final decoded = jsonDecode(created.body) as Map<String, dynamic>;
    return decoded['id'] as String;
  }

  Future<DriveFileRef?> _findByName(
    String folderId,
    String name,
    Map<String, String> headers,
  ) async {
    final query = "'$folderId' in parents and trashed = false "
        "and name = '${_escapeQueryValue(name)}'";
    final uri = Uri.parse(_filesEndpoint).replace(queryParameters: {
      'q': query,
      'fields': 'files(id,name,size)',
      'pageSize': '10',
    });
    final response = await _httpClient.get(uri, headers: headers);
    _expectOk(response, 'look up $name in Drive');
    final found = _parseFileList(response.body);
    return found.isEmpty ? null : found.first;
  }

  List<DriveFileRef> _parseFileList(String body) {
    final decoded = jsonDecode(body) as Map<String, dynamic>;
    final files = decoded['files'] as List<dynamic>? ?? const [];
    return [
      for (final file in files)
        DriveFileRef(
          id: (file as Map<String, dynamic>)['id'] as String,
          name: file['name'] as String,
          sizeBytes: file['size'] != null
              ? int.tryParse(file['size'] as String)
              : null,
        ),
    ];
  }

  String _escapeQueryValue(String value) => value.replaceAll("'", r"\'");

  void _expectOk(http.Response response, String what) {
    if (response.statusCode >= 200 && response.statusCode < 300) return;
    throw DriveDropException(
      'Could not $what (Drive answered ${response.statusCode})',
    );
  }
}
