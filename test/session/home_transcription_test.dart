import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:libreomi/core/models.dart';
import 'package:libreomi/data/recording_repo.dart';
import 'package:libreomi/services/drive_drop_client.dart';
import 'package:libreomi/session/conversation_finalizer.dart';
import 'package:libreomi/session/home_transcription.dart';
import 'package:libreomi/session/recording_store.dart';
import 'package:libreomi/session/transcription_router.dart';
import 'package:libreomi/transcription/transcriber.dart';
import 'package:sqflite/sqflite.dart';

import '../data/test_db.dart';

/// An in-memory [DriveDropClient]: folders of named byte blobs, with
/// every operation appended to a shared event log so tests can assert
/// ordering against the egress log's writes (the log-before-send rule
/// is an ordering claim, so both sides write into one list).
class FakeDriveDropClient implements DriveDropClient {
  FakeDriveDropClient(this.events);

  final List<String> events;
  final Map<String, Map<String, DriveFileRef>> _folders = {};
  final Map<String, Uint8List> _contents = {};
  final Map<String, String> _names = {};
  Object? uploadError;
  Object? listError;
  var _nextId = 0;

  static const dropFolder = 'drop-folder';
  static const resultsFolder = 'results-folder';

  /// Places a file without logging an event: the rig's writes are not
  /// the phone's sends.
  void seed(String folderId, String name, List<int> bytes) {
    final id = 'file-${_nextId++}';
    _folders.putIfAbsent(folderId, () => {})[name] =
        DriveFileRef(id: id, name: name, sizeBytes: bytes.length);
    _contents[id] = Uint8List.fromList(bytes);
    _names[id] = name;
  }

  bool hasFile(String folderId, String name) =>
      _folders[folderId]?.containsKey(name) ?? false;

  Uint8List? fileBytes(String folderId, String name) {
    final ref = _folders[folderId]?[name];
    return ref == null ? null : _contents[ref.id];
  }

  @override
  Future<DriveFileRef> upload({
    required String folderId,
    required String name,
    required List<int> bytes,
    String? contentType,
  }) async {
    events.add('upload:$name');
    final error = uploadError;
    if (error != null) throw error;
    seed(folderId, name, bytes);
    return _folders[folderId]![name]!;
  }

  @override
  Future<List<DriveFileRef>> listByPrefix(
    String folderId,
    String prefix,
  ) async {
    final error = listError;
    if (error != null) throw error;
    return [
      for (final ref in (_folders[folderId] ?? {}).values)
        if (ref.name.startsWith(prefix)) ref,
    ];
  }

  @override
  Future<Uint8List> download(String fileId) async {
    final bytes = _contents[fileId];
    if (bytes == null) throw StateError('no such file: $fileId');
    return bytes;
  }

  @override
  Future<void> delete(String fileId) async {
    events.add('delete:${_names[fileId]}');
    _contents.remove(fileId);
    for (final folder in _folders.values) {
      folder.removeWhere((_, ref) => ref.id == fileId);
    }
  }

  @override
  Future<({String dropFolderId, String resultsFolderId})>
      ensureHomeFolders() async =>
          (dropFolderId: dropFolder, resultsFolderId: resultsFolder);

  @override
  Future<void> connect() async {}
}

class _FakeBackend implements FileTranscriber {
  @override
  Future<List<TranscriptSegment>> transcribe(File wav) async => [
        TranscriptSegment(
          text: 'On-device transcript.',
          speakerId: 0,
          startTime: 0,
          endTime: 1,
        ),
      ];
}

Uint8List framedFile() {
  final frame = Uint8List(3200);
  final out = BytesBuilder();
  out.add([
    frame.length & 0xFF,
    (frame.length >> 8) & 0xFF,
    (frame.length >> 16) & 0xFF,
    (frame.length >> 24) & 0xFF,
  ]);
  out.add(frame);
  return out.toBytes();
}

void main() {
  useFfiDatabaseFactory();

  late Directory tempDir;
  late Database db;
  late RecordingStore store;
  late List<Conversation> enqueued;
  late List<String> events;
  late FakeDriveDropClient drive;
  late List<String> encryptKeys;
  Object? encryptError;
  var egressThrows = false;

  final t0 = DateTime(2026, 9, 1, 9);

  Future<Uint8List> fakeEncrypt(Uint8List plain, String key) async {
    encryptKeys.add(key);
    final error = encryptError;
    if (error != null) throw error;
    return Uint8List.fromList([
      ...utf8.encode('AGE['),
      ...plain,
      ...utf8.encode(']'),
    ]);
  }

  HomeTranscriptionCoordinator coordinator() => HomeTranscriptionCoordinator(
        store: store,
        client: drive,
        encryptor: fakeEncrypt,
        finalizer: ConversationFinalizer(
          database: () async => db,
          enqueue: (c) async => enqueued.add(c),
          scheduleReminder: (
              {required id, required title, required dueDate}) async {},
        ),
        sendLoggerFor: (recording) => ({
          required String destination,
          required String kind,
          required int byteCount,
          String? note,
        }) async {
          events.add('egress:$destination:$kind:$byteCount');
          if (egressThrows) throw StateError('egress write failed');
        },
        recipientPublicKey: () => 'age1testrecipient',
        dropFolderId: () => FakeDriveDropClient.dropFolder,
        resultsFolderId: () => FakeDriveDropClient.resultsFolder,
      );

  Future<Recording> seedRecording(
    String name, {
    bool held = false,
    bool isPrivate = false,
    PrivateDestination destination = PrivateDestination.onDevice,
  }) async {
    final file = File('${tempDir.path}/${name}_opus.bin');
    await file.writeAsBytes(framedFile());
    final recording = await store.registerDrainedRecording(
      audioPath: file.path,
      recordedAt: t0,
    );
    if (held) await store.setHeld(recording.id, true);
    if (isPrivate) await store.setPrivate(recording.id, true);
    if (destination != PrivateDestination.onDevice) {
      await store.setPrivateDestination(recording.id, destination);
    }
    return (await RecordingRepo(db).byId(recording.id))!;
  }

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('home_transcription');
    db = await openTestDb();
    enqueued = [];
    events = [];
    encryptKeys = [];
    encryptError = null;
    egressThrows = false;
    drive = FakeDriveDropClient(events);
    store = RecordingStore(
      database: () async => db,
      recordingsDirectory: () async => tempDir,
      encoderFactory: () async => null,
    );
  });

  tearDown(() async {
    await db.close();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  group('routeForRecording — home destination', () {
    Recording recording({
      bool isPrivate = false,
      PrivateDestination destination = PrivateDestination.onDevice,
    }) =>
        Recording(
          id: 'r',
          source: RecordingSource.sdcard,
          audioPath: '/tmp/r.bin',
          recordedAt: t0,
          createdAt: t0,
          isPrivate: isPrivate,
          privateDestination: destination,
        );

    test('private + home + configured routes home', () {
      expect(
        routeForRecording(
          recording(
            isPrivate: true,
            destination: PrivateDestination.home,
          ),
          hasGeminiKey: true,
          homeConfigured: true,
        ),
        TranscriptionRoute.home,
      );
    });

    test('private + home + unconfigured falls back to on-device', () {
      expect(
        routeForRecording(
          recording(
            isPrivate: true,
            destination: PrivateDestination.home,
          ),
          hasGeminiKey: true,
          homeConfigured: false,
        ),
        TranscriptionRoute.onDevice,
      );
    });

    test('private + on-device destination stays on-device even when '
        'the home system is configured', () {
      expect(
        routeForRecording(
          recording(isPrivate: true),
          hasGeminiKey: true,
          homeConfigured: true,
        ),
        TranscriptionRoute.onDevice,
      );
    });

    test('the destination means nothing without the private mark', () {
      expect(
        routeForRecording(
          recording(destination: PrivateDestination.home),
          hasGeminiKey: true,
          homeConfigured: true,
        ),
        TranscriptionRoute.geminiBatch,
      );
    });
  });

  group('uploadRecording', () {
    test('uploads manifest then encrypted audio, each egress-logged '
        'before it is sent, and stamps the row', () async {
      final recording = await seedRecording(
        'a',
        isPrivate: true,
        destination: PrivateDestination.home,
      );

      final outcome = await coordinator().uploadRecording(recording);

      expect(outcome, HomeUploadOutcome.uploaded);
      expect(encryptKeys, ['age1testrecipient']);
      // The order is the rule: log, send, log, send.
      expect(events, [
        startsWith('egress:drive-drop:manifest:'),
        'upload:${recording.id}.json',
        startsWith('egress:drive-drop:audio:'),
        'upload:${recording.id}.age',
      ]);
      // What landed in the drop is the encryptor's output over the
      // stored file, not the stored bytes themselves.
      final uploaded = drive.fileBytes(
        FakeDriveDropClient.dropFolder,
        '${recording.id}.age',
      );
      expect(utf8.decode(uploaded!.take(4).toList()), 'AGE[');
      expect(uploaded.length, greaterThan(framedFile().length));
      // The manifest describes the recording to the rig.
      final manifest = jsonDecode(utf8.decode(drive.fileBytes(
        FakeDriveDropClient.dropFolder,
        '${recording.id}.json',
      )!)) as Map<String, dynamic>;
      expect(manifest['recording_id'], recording.id);
      expect(manifest['recorded_at_ms'], t0.millisecondsSinceEpoch);
      expect(manifest['format'], 'opus-framed');
      expect(manifest['encryption'], 'age-x25519');
      // And the row carries the stamp that makes this idempotent.
      final row = await RecordingRepo(db).byId(recording.id);
      expect(row!.homeUploadedAt, isNotNull);
    });

    test('a second upload of a stamped recording sends nothing',
        () async {
      final recording = await seedRecording(
        'a',
        isPrivate: true,
        destination: PrivateDestination.home,
      );
      await coordinator().uploadRecording(recording);
      events.clear();

      final again = await coordinator().uploadRecording(
        (await RecordingRepo(db).byId(recording.id))!,
      );

      expect(again, HomeUploadOutcome.alreadyUploaded);
      expect(events, isEmpty);
    });

    test('a held recording is refused: nothing encrypted, logged or '
        'sent', () async {
      final recording = await seedRecording(
        'a',
        held: true,
        isPrivate: true,
        destination: PrivateDestination.home,
      );

      await coordinator().uploadRecording(recording);

      expect(events, isEmpty);
      expect(encryptKeys, isEmpty);
    });

    test('a throwing egress logger aborts the upload unsent', () async {
      final recording = await seedRecording(
        'a',
        isPrivate: true,
        destination: PrivateDestination.home,
      );
      egressThrows = true;

      await expectLater(
        coordinator().uploadRecording(recording),
        throwsStateError,
      );
      expect(events.where((e) => e.startsWith('upload:')), isEmpty);
      final row = await RecordingRepo(db).byId(recording.id);
      expect(row!.homeUploadedAt, isNull);
    });

    test('a Drive failure mid-upload leaves the recording unstamped '
        'for a later retry', () async {
      final recording = await seedRecording(
        'a',
        isPrivate: true,
        destination: PrivateDestination.home,
      );
      drive.uploadError = StateError('drive unreachable');

      await expectLater(
        coordinator().uploadRecording(recording),
        throwsStateError,
      );
      final row = await RecordingRepo(db).byId(recording.id);
      expect(row!.homeUploadedAt, isNull);
    });

    test('a missing stored file fails before anything is sent',
        () async {
      final recording = await seedRecording(
        'a',
        isPrivate: true,
        destination: PrivateDestination.home,
      );
      await File(recording.audioPath).delete();

      await expectLater(
        coordinator().uploadRecording(recording),
        throwsStateError,
      );
      expect(events.where((e) => e.startsWith('upload:')), isEmpty);
    });
  });

  group('pollResults', () {
    Future<Recording> seedAwaiting(String name) async {
      final recording = await seedRecording(
        name,
        isPrivate: true,
        destination: PrivateDestination.home,
      );
      await store.markTranscribing(recording.id);
      await store.markHomeUploaded(recording.id, t0);
      return (await RecordingRepo(db).byId(recording.id))!;
    }

    Uint8List resultJson(Map<String, Object?> body) =>
        Uint8List.fromList(utf8.encode(jsonEncode(body)));

    test('a finished result is ingested into a conversation and the '
        'recording advances to done', () async {
      final recording = await seedAwaiting('a');
      drive.seed(
        FakeDriveDropClient.resultsFolder,
        '${recording.id}.result.json',
        resultJson({
          'status': 'done',
          'segments': [
            TranscriptSegment(
              text: 'Hello from the rig.',
              speakerId: 2,
              startTime: 1.5,
              endTime: 3,
            ).toJson(),
          ],
        }),
      );
      drive.seed(
        FakeDriveDropClient.resultsFolder,
        '${recording.id}.status.json',
        resultJson({'state': 'done'}),
      );

      final resolved = await coordinator().pollResults(maxAttempts: 5);

      expect(resolved, 1);
      final row = await RecordingRepo(db).byId(recording.id);
      expect(row!.state, RecordingState.done);
      expect(row.conversationId, isNotNull);
      expect(enqueued, hasLength(1));
      final segment = enqueued.single.segments.single;
      expect(segment.text, 'Hello from the rig.');
      expect(segment.speakerId, 2);
      // Wall-clock stamped off the recording's own start, like every
      // other route's output.
      expect(segment.startAt, t0.add(const Duration(milliseconds: 1500)));
      // Consumed results files are cleaned up.
      expect(
        drive.hasFile(
          FakeDriveDropClient.resultsFolder,
          '${recording.id}.result.json',
        ),
        isFalse,
      );
      expect(
        drive.hasFile(
          FakeDriveDropClient.resultsFolder,
          '${recording.id}.status.json',
        ),
        isFalse,
      );
    });

    test('a rig-reported failure fails the recording with its reason',
        () async {
      final recording = await seedAwaiting('a');
      drive.seed(
        FakeDriveDropClient.resultsFolder,
        '${recording.id}.status.json',
        resultJson({'state': 'failed', 'error': 'whisper ran out of memory'}),
      );

      final resolved = await coordinator().pollResults(maxAttempts: 5);

      expect(resolved, 1);
      final row = await RecordingRepo(db).byId(recording.id);
      expect(row!.state, RecordingState.failed);
      expect(row.stateError, 'whisper ran out of memory');
      expect(row.attempts, 1);
    });

    test('a failure carried in the result file itself is honoured',
        () async {
      final recording = await seedAwaiting('a');
      drive.seed(
        FakeDriveDropClient.resultsFolder,
        '${recording.id}.result.json',
        resultJson({'status': 'failed', 'error': 'no speech found'}),
      );

      await coordinator().pollResults(maxAttempts: 5);

      final row = await RecordingRepo(db).byId(recording.id);
      expect(row!.state, RecordingState.failed);
      expect(row.stateError, 'no speech found');
      expect(row.attempts, 1);
    });

    test('a malformed result fails the recording and counts an attempt',
        () async {
      final recording = await seedAwaiting('a');
      drive.seed(
        FakeDriveDropClient.resultsFolder,
        '${recording.id}.result.json',
        Uint8List.fromList(utf8.encode('this is not json')),
      );

      await coordinator().pollResults(maxAttempts: 5);

      final row = await RecordingRepo(db).byId(recording.id);
      expect(row!.state, RecordingState.failed);
      expect(row.stateError, contains('could not be parsed'));
      expect(row.attempts, 1);
    });

    test('a done result with no segments fails as no speech', () async {
      final recording = await seedAwaiting('a');
      drive.seed(
        FakeDriveDropClient.resultsFolder,
        '${recording.id}.result.json',
        resultJson({'status': 'done', 'segments': []}),
      );

      await coordinator().pollResults(maxAttempts: 5);

      final row = await RecordingRepo(db).byId(recording.id);
      expect(row!.state, RecordingState.failed);
      expect(row.stateError, contains('no speech'));
    });

    test('nothing in the folder: the recording keeps waiting', () async {
      final recording = await seedAwaiting('a');

      final resolved = await coordinator().pollResults(maxAttempts: 5);

      expect(resolved, 0);
      final row = await RecordingRepo(db).byId(recording.id);
      expect(row!.state, RecordingState.transcribing);
      expect(row.attempts, 0);
    });

    test('a Drive listing failure resolves nothing and burns no attempt',
        () async {
      final recording = await seedAwaiting('a');
      drive.listError = StateError('drive unreachable');

      final resolved = await coordinator().pollResults(maxAttempts: 5);

      expect(resolved, 0);
      final row = await RecordingRepo(db).byId(recording.id);
      expect(row!.state, RecordingState.transcribing);
      expect(row.attempts, 0);
    });

    test('a held recording is not resolved even with a result waiting',
        () async {
      final recording = await seedAwaiting('a');
      await store.setHeld(recording.id, true);
      drive.seed(
        FakeDriveDropClient.resultsFolder,
        '${recording.id}.result.json',
        resultJson({
          'status': 'done',
          'segments': [
            TranscriptSegment(
              text: 'Should not land yet.',
              speakerId: 0,
              startTime: 0,
              endTime: 1,
            ).toJson(),
          ],
        }),
      );

      final resolved = await coordinator().pollResults(maxAttempts: 5);

      expect(resolved, 0);
      expect(enqueued, isEmpty);
    });
  });

  group('router integration', () {
    late List<(String, TranscriptionRoute)> factoryCalls;
    var homeConfigured = true;

    TranscriptionRouter router() => TranscriptionRouter(
          store: store,
          finalizer: ConversationFinalizer(
            database: () async => db,
            enqueue: (c) async => enqueued.add(c),
            scheduleReminder: (
                {required id, required title, required dueDate}) async {},
          ),
          backendFactory: (recording, route) {
            factoryCalls.add((recording.id, route));
            return _FakeBackend();
          },
          hasGeminiKey: () => true,
          drainConditionsMet: () async => true,
          temporaryDirectory: () async => tempDir,
          opusDecoder: (frames) async {
            final out = BytesBuilder();
            for (final f in frames) {
              out.add(f);
            }
            return out.toBytes();
          },
          homeCoordinator: coordinator(),
          homeConfigured: () => homeConfigured,
        );

    setUp(() {
      factoryCalls = [];
      homeConfigured = true;
    });

    test('a drain uploads a home-destined recording instead of '
        'transcribing it, and a later drain ingests the result',
        () async {
      final recording = await seedRecording(
        'a',
        isPrivate: true,
        destination: PrivateDestination.home,
      );

      await router().drainOnce();

      expect(factoryCalls, isEmpty);
      var row = await RecordingRepo(db).byId(recording.id);
      expect(row!.state, RecordingState.transcribing);
      expect(row.homeUploadedAt, isNotNull);
      expect(
        drive.hasFile(
          FakeDriveDropClient.dropFolder,
          '${recording.id}.age',
        ),
        isTrue,
      );

      // The rig answers; the next drain finishes the recording.
      drive.seed(
        FakeDriveDropClient.resultsFolder,
        '${recording.id}.result.json',
        Uint8List.fromList(utf8.encode(jsonEncode({
          'status': 'done',
          'segments': [
            TranscriptSegment(
              text: 'From home.',
              speakerId: 1,
              startTime: 0,
              endTime: 2,
            ).toJson(),
          ],
        }))),
      );
      await router().drainOnce();

      row = await RecordingRepo(db).byId(recording.id);
      expect(row!.state, RecordingState.done);
      expect(enqueued.single.segments.single.text, 'From home.');
    });

    test('home-destined but unconfigured drains on-device', () async {
      homeConfigured = false;
      final recording = await seedRecording(
        'a',
        isPrivate: true,
        destination: PrivateDestination.home,
      );

      await router().drainOnce();

      expect(factoryCalls, [(recording.id, TranscriptionRoute.onDevice)]);
      expect(events.where((e) => e.startsWith('upload:')), isEmpty);
    });

    test('a held home-destined recording is never uploaded', () async {
      final recording = await seedRecording(
        'a',
        held: true,
        isPrivate: true,
        destination: PrivateDestination.home,
      );

      final attempted = await router().drainOnce();

      expect(attempted, 0);
      expect(events, isEmpty);
      final row = await RecordingRepo(db).byId(recording.id);
      expect(row!.homeUploadedAt, isNull);
    });

    test('an upload failure in a drain fails the recording with an '
        'attempt counted', () async {
      final recording = await seedRecording(
        'a',
        isPrivate: true,
        destination: PrivateDestination.home,
      );
      drive.uploadError = StateError('drive unreachable');

      await router().drainOnce();

      final row = await RecordingRepo(db).byId(recording.id);
      expect(row!.state, RecordingState.failed);
      expect(row.stateError, contains('drive unreachable'));
      expect(row.attempts, 1);
    });

    test('a manual backend for a home-destined recording is on-device',
        () async {
      final recording = await seedRecording(
        'a',
        isPrivate: true,
        destination: PrivateDestination.home,
      );

      router().backendFor(recording);

      expect(factoryCalls, [(recording.id, TranscriptionRoute.onDevice)]);
    });
  });

  group('the Drive contract shapes', () {
    test('the manifest names the format the rig decodes', () {
      final recording = Recording(
        id: 'rec-1',
        source: RecordingSource.sdcard,
        audioPath: '/tmp/rec-1.bin',
        recordedAt: t0,
        createdAt: t0,
        durationSeconds: 42,
      );
      final manifest = jsonDecode(
        utf8.decode(buildHomeManifest(recording)),
      ) as Map<String, dynamic>;
      expect(manifest, {
        'version': 1,
        'recording_id': 'rec-1',
        'recorded_at_ms': t0.millisecondsSinceEpoch,
        'duration_seconds': 42.0,
        'format': 'opus-framed',
        'sample_rate': 16000,
        'channels': 1,
        'encryption': 'age-x25519',
      });
    });

    test('a segment round-trips through the result shape unchanged',
        () {
      final segment = TranscriptSegment(
        text: 'Round trip.',
        speakerId: 3,
        startTime: 2.25,
        endTime: 4.5,
        isUser: true,
      );
      final result = parseHomeResult(Uint8List.fromList(utf8.encode(
        jsonEncode({
          'status': 'done',
          'segments': [segment.toJson()],
        }),
      )));
      expect(result.isDone, isTrue);
      final parsed = result.segments!.single;
      expect(parsed.text, 'Round trip.');
      expect(parsed.speakerId, 3);
      expect(parsed.startTime, 2.25);
      expect(parsed.endTime, 4.5);
      expect(parsed.isUser, isTrue);
    });

    test('an unknown result status is a parse failure, not a guess',
        () {
      expect(
        () => parseHomeResult(Uint8List.fromList(
          utf8.encode(jsonEncode({'status': 'pending'})),
        )),
        throwsFormatException,
      );
    });

    test('status failure parsing only fires on a failed state', () {
      Uint8List status(Map<String, Object?> body) =>
          Uint8List.fromList(utf8.encode(jsonEncode(body)));
      expect(
        homeStatusFailure(status({'state': 'failed', 'error': 'boom'})),
        'boom',
      );
      expect(homeStatusFailure(status({'state': 'transcribing'})), isNull);
      expect(
        homeStatusFailure(Uint8List.fromList(utf8.encode('junk'))),
        isNull,
      );
    });
  });
}
