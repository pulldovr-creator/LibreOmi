import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:libreomi/core/models.dart';
import 'package:libreomi/data/recording_repo.dart';
import 'package:libreomi/session/conversation_finalizer.dart';
import 'package:libreomi/session/recording_store.dart';
import 'package:libreomi/session/transcription_router.dart';
import 'package:libreomi/transcription/transcriber.dart';
import 'package:sqflite/sqflite.dart';

import '../data/test_db.dart';

class _FakeBackend implements FileTranscriber {
  _FakeBackend({this.error});

  final Object? error;

  @override
  Future<List<TranscriptSegment>> transcribe(File wav) async {
    final failure = error;
    if (failure != null) throw failure;
    return [
      TranscriptSegment(
        text: 'Drained and transcribed.',
        speakerId: 1,
        startTime: 0,
        endTime: 1,
      ),
    ];
  }
}

Uint8List framedFile() {
  // One frame whose bytes are themselves valid PCM for the fake
  // decoder (which concatenates frames): 0.1 s of silence.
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
  late List<(String, TranscriptionRoute)> factoryCalls;
  late bool Function() conditions;
  Object? backendError;

  final t0 = DateTime(2026, 9, 1, 9);

  TranscriptionRouter router({bool hasKey = true}) => TranscriptionRouter(
        store: store,
        finalizer: ConversationFinalizer(
          database: () async => db,
          enqueue: (c) async => enqueued.add(c),
          scheduleReminder: (
              {required id, required title, required dueDate}) async {},
        ),
        backendFactory: (recording, route) {
          factoryCalls.add((recording.id, route));
          return _FakeBackend(error: backendError);
        },
        hasGeminiKey: () => hasKey,
        drainConditionsMet: () async => conditions(),
        temporaryDirectory: () async => tempDir,
        opusDecoder: (frames) async {
          final out = BytesBuilder();
          for (final f in frames) {
            out.add(f);
          }
          return out.toBytes();
        },
      );

  Future<Recording> seedRecording(
    String name, {
    bool held = false,
    bool isPrivate = false,
    bool kept = false,
  }) async {
    final file = File('${tempDir.path}/${name}_opus.bin');
    await file.writeAsBytes(framedFile());
    final recording = await store.registerDrainedRecording(
      audioPath: file.path,
      recordedAt: t0,
    );
    if (held) await store.setHeld(recording.id, true);
    if (isPrivate) await store.setPrivate(recording.id, true);
    if (kept) await store.setKept(recording.id, true);
    return (await RecordingRepo(db).byId(recording.id))!;
  }

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('transcription_router');
    db = await openTestDb();
    enqueued = [];
    factoryCalls = [];
    backendError = null;
    conditions = () => true;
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

  group('routeForRecording', () {
    Recording recording({bool isPrivate = false, bool kept = false}) =>
        Recording(
          id: 'r',
          source: RecordingSource.sdcard,
          audioPath: '/tmp/r.bin',
          recordedAt: t0,
          createdAt: t0,
          isPrivate: isPrivate,
          isKept: kept,
        );

    test('kept with a key takes the transcribe model', () {
      expect(
        routeForRecording(recording(kept: true), hasGeminiKey: true),
        TranscriptionRoute.geminiTranscribe,
      );
    });

    test('not kept with a key takes the batch model', () {
      expect(
        routeForRecording(recording(), hasGeminiKey: true),
        TranscriptionRoute.geminiBatch,
      );
    });

    test('private routes on-device even when kept with a key', () {
      expect(
        routeForRecording(
          recording(isPrivate: true, kept: true),
          hasGeminiKey: true,
        ),
        TranscriptionRoute.onDevice,
      );
    });

    test('no key routes everything on-device', () {
      expect(
        routeForRecording(recording(kept: true), hasGeminiKey: false),
        TranscriptionRoute.onDevice,
      );
      expect(
        routeForRecording(recording(), hasGeminiKey: false),
        TranscriptionRoute.onDevice,
      );
    });
  });

  group('drainOnce', () {
    test('conditions unmet: nothing is attempted or sent', () async {
      final recording = await seedRecording('a');
      conditions = () => false;

      final attempted = await router().drainOnce();

      expect(attempted, 0);
      expect(factoryCalls, isEmpty);
      expect(
        (await RecordingRepo(db).byId(recording.id))!.state,
        RecordingState.captured,
      );
    });

    test('a drained recording advances to done with its conversation',
        () async {
      final recording = await seedRecording('a');

      final attempted = await router().drainOnce();

      expect(attempted, 1);
      expect(factoryCalls, [(recording.id, TranscriptionRoute.geminiBatch)]);
      final done = await RecordingRepo(db).byId(recording.id);
      expect(done!.state, RecordingState.done);
      expect(done.conversationId, isNotNull);
      expect(done.transcribedAt, isNotNull);
      expect(enqueued, hasLength(1));
      expect(enqueued.single.segments.single.text,
          'Drained and transcribed.');
      expect(enqueued.single.segments.single.speakerId, 1);
    });

    test('a kept recording takes the transcribe route in a drain',
        () async {
      final recording = await seedRecording('a', kept: true);
      await router().drainOnce();
      expect(
        factoryCalls,
        [(recording.id, TranscriptionRoute.geminiTranscribe)],
      );
    });

    test('a private recording takes the on-device route in a drain',
        () async {
      final recording = await seedRecording('a', isPrivate: true);
      await router().drainOnce();
      expect(factoryCalls, [(recording.id, TranscriptionRoute.onDevice)]);
    });

    test('a held recording is never attempted', () async {
      final recording = await seedRecording('a', held: true);

      final attempted = await router().drainOnce();

      expect(attempted, 0);
      expect(factoryCalls, isEmpty);
      final read = await RecordingRepo(db).byId(recording.id);
      expect(read!.state, RecordingState.captured);
      expect(read.isHeld, isTrue);
    });

    test('processRecording refuses a held recording directly too',
        () async {
      final recording = await seedRecording('a', held: true);
      await router().processRecording(recording);
      expect(factoryCalls, isEmpty);
    });

    test('a failing backend leaves the recording failed with attempts',
        () async {
      final recording = await seedRecording('a');
      backendError = StateError('backend exploded');

      final attempted = await router().drainOnce();

      expect(attempted, 1);
      final failed = await RecordingRepo(db).byId(recording.id);
      expect(failed!.state, RecordingState.failed);
      expect(failed.stateError, contains('backend exploded'));
      expect(failed.attempts, 1);
    });

    test('conditions dropping mid-drain stops the pass', () async {
      final first = await seedRecording('a');
      await seedRecording('b');
      var checks = 0;
      // Pass-start check, then one per recording: the third check
      // (before the second recording) reports the charger pulled.
      conditions = () => ++checks < 3;

      final attempted = await router().drainOnce();

      expect(attempted, 1);
      expect(factoryCalls.map((c) => c.$1), [first.id]);
    });
  });
}
