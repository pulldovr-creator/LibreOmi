import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import 'package:libreomi/audio/opus_encoder.dart';
import 'package:libreomi/audio/wav.dart';
import 'package:libreomi/core/clock.dart';
import 'package:libreomi/core/models.dart';
import 'package:libreomi/data/recording_repo.dart';
import 'package:libreomi/session/recording_store.dart';
import 'package:libreomi/session/sdcard_import.dart';

import '../data/test_db.dart';

/// A deterministic stand-in for the native Opus encoder: each packet
/// is the first [packetSize] bytes of the frame it was handed, so a
/// test can count frames exactly and tell them apart by content. The
/// real codec's fidelity and size are the native test file's business;
/// here only the store's framing and bookkeeping matter.
class FakeFrameEncoder implements OpusFrameEncoder {
  static const int packetSize = 48;

  bool disposed = false;

  @override
  Uint8List? encode(Int16List frameSamples) {
    final bytes = Uint8List(frameSamples.length * 2);
    final view = ByteData.sublistView(bytes);
    for (var i = 0; i < frameSamples.length; i++) {
      view.setInt16(i * 2, frameSamples[i], Endian.little);
    }
    return Uint8List.sublistView(bytes, 0, packetSize);
  }

  @override
  void dispose() => disposed = true;
}

void main() {
  useFfiDatabaseFactory();

  late Directory tempDir;
  late Database db;
  late FixedClock clock;
  late RecordingStore store;

  final t0 = DateTime.fromMillisecondsSinceEpoch(1700000000000);

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('recording_store_test');
    addTearDown(() async {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });
    db = await openTestDb();
    clock = FixedClock(t0);
    store = RecordingStore(
      database: () async => db,
      recordingsDirectory: () async =>
          Directory('${tempDir.path}/recordings'),
      clock: clock,
      encoderFactory: () async => FakeFrameEncoder(),
    );
  });

  Future<Recording?> rowFor(String conversationId) =>
      RecordingRepo(db).byConversationId(conversationId);

  /// One second of 16 kHz mono PCM16 silence.
  Uint8List pcmSecond() => Uint8List(wavSampleRate * 2);

  group('live capture', () {
    test('writes framed Opus packets the import path reads back, '
        'state done', () async {
      store.captureStarted('c1', t0);
      store.captureAudio('c1', pcmSecond());
      store.captureAudio('c1', pcmSecond());
      store.captureEnded('c1');
      await store.settle('c1');

      var row = await rowFor('c1');
      expect(row, isNotNull);
      expect(row!.state, RecordingState.queued);
      expect(row.source, RecordingSource.live);
      expect(row.durationSeconds, 2.0);
      // Two seconds is 100 frames of 20 ms; each is stored as a
      // 4-byte length plus the fake encoder's packet.
      const storedFrameBytes = 4 + FakeFrameEncoder.packetSize;
      expect(row.sizeBytes, 100 * storedFrameBytes);
      expect(row.audioPath, endsWith('_opus.bin'));

      // The same reader the SD-card import path uses.
      final frames =
          readFramedPackets(await File(row.audioPath).readAsBytes());
      expect(frames, hasLength(100));
      expect(frames.first, hasLength(FakeFrameEncoder.packetSize));

      store.transcriptionStarted('c1');
      store.transcriptionFinished('c1');
      await store.settle('c1');

      row = await rowFor('c1');
      expect(row!.state, RecordingState.done);
      expect(row.transcribedAt, t0);
    });

    test('frames are cut across chunk boundaries and the partial '
        'tail is flushed at the end', () async {
      // 30 ms of audio in two uneven chunks: one whole 20 ms frame
      // plus a 10 ms tail that only the end-of-capture flush can
      // store, padded to a frame of its own.
      store.captureStarted('c1', t0);
      store.captureAudio('c1', Uint8List(500));
      store.captureAudio('c1', Uint8List(460));
      store.captureEnded('c1');
      await store.settle('c1');

      final row = await rowFor('c1');
      expect(row, isNotNull);
      expect(row!.durationSeconds, 0.03);
      final frames =
          readFramedPackets(await File(row.audioPath).readAsBytes());
      expect(frames, hasLength(2));
    });

    test('a capture whose encoder is unavailable stores nothing',
        () async {
      final noEncoder = RecordingStore(
        database: () async => db,
        recordingsDirectory: () async =>
            Directory('${tempDir.path}/recordings'),
        clock: clock,
        encoderFactory: () async => null,
      );
      noEncoder.captureStarted('c1', t0);
      noEncoder.captureAudio('c1', pcmSecond());
      noEncoder.captureEnded('c1');
      await noEncoder.settle('c1');

      expect(await rowFor('c1'), isNull);
      final dir = Directory('${tempDir.path}/recordings');
      expect(await dir.list().toList(), isEmpty);
    });

    test('a capture whose encoder fails to build stores nothing',
        () async {
      final broken = RecordingStore(
        database: () async => db,
        recordingsDirectory: () async =>
            Directory('${tempDir.path}/recordings'),
        clock: clock,
        encoderFactory: () async => throw StateError('no library'),
      );
      broken.captureStarted('c1', t0);
      broken.captureAudio('c1', pcmSecond());
      broken.captureEnded('c1');
      await broken.settle('c1');

      expect(await rowFor('c1'), isNull);
    });

    test('a failed transcription keeps the audio and records the error',
        () async {
      store.captureStarted('c1', t0);
      store.captureAudio('c1', pcmSecond());
      store.captureEnded('c1');
      store.transcriptionStarted('c1');
      store.transcriptionFailed('c1', 'worker died');
      await store.settle('c1');

      final row = await rowFor('c1');
      expect(row!.state, RecordingState.failed);
      expect(row.stateError, 'worker died');
      expect(await File(row.audioPath).exists(), isTrue);
    });

    test('a discarded capture leaves neither file nor row', () async {
      store.captureStarted('c1', t0);
      store.captureAudio('c1', pcmSecond());
      store.captureDiscarded('c1');
      await store.settle('c1');

      expect(await rowFor('c1'), isNull);
      final dir = Directory('${tempDir.path}/recordings');
      expect(await dir.exists(), isTrue);
      expect(await dir.list().toList(), isEmpty);
    });

    test('a discard after the capture ended is a no-op', () async {
      store.captureStarted('c1', t0);
      store.captureAudio('c1', pcmSecond());
      store.captureEnded('c1');
      // The session clears its conversation pointer after the hand-off;
      // that clear must not read as an abandonment.
      store.captureDiscarded('c1');
      await store.settle('c1');

      final row = await rowFor('c1');
      expect(row, isNotNull);
      expect(await File(row!.audioPath).exists(), isTrue);
    });

    test('an ended capture with no audio leaves no row', () async {
      store.captureStarted('c1', t0);
      store.captureEnded('c1');
      await store.settle('c1');

      expect(await rowFor('c1'), isNull);
    });

    test('audio for an unknown conversation is dropped', () async {
      store.captureAudio('nope', pcmSecond());
      store.captureEnded('nope');
      await store.settle('nope');

      expect(await rowFor('nope'), isNull);
    });
  });

  group('drained recordings', () {
    test('registers a row for the synced file, idempotently', () async {
      final bin = File('${tempDir.path}/sdcard_audio_opus_16000_1_1.bin');
      await bin.writeAsBytes(List<int>.filled(100, 7));

      final first = await store.registerDrainedRecording(
        audioPath: bin.path,
        recordedAt: t0,
        durationSeconds: 30,
      );
      final second = await store.registerDrainedRecording(
        audioPath: bin.path,
        recordedAt: t0,
      );

      expect(second.id, first.id);
      expect(first.source, RecordingSource.sdcard);
      expect(first.state, RecordingState.captured);
      expect(first.sizeBytes, 100);
      expect(first.durationSeconds, 30.0);
      expect(await RecordingRepo(db).all(), hasLength(1));
    });

    test('state transitions by id link the conversation on done', () async {
      final bin = File('${tempDir.path}/a.bin');
      await bin.writeAsBytes([1, 2, 3]);
      final recording = await store.registerDrainedRecording(
        audioPath: bin.path,
        recordedAt: t0,
      );

      await store.markTranscribing(recording.id);
      expect(
        (await RecordingRepo(db).byId(recording.id))!.state,
        RecordingState.transcribing,
      );

      await store.markDone(recording.id, conversationId: 'c9');
      final done = await RecordingRepo(db).byId(recording.id);
      expect(done!.state, RecordingState.done);
      expect(done.conversationId, 'c9');
      expect(done.transcribedAt, t0);
    });

    test('drainableRecordings applies the router rules', () async {
      final repo = RecordingRepo(db);
      Future<void> seed(
        String id,
        RecordingSource source,
        RecordingState state, {
        bool held = false,
        int attempts = 0,
        bool audioDeleted = false,
        int recordedOffsetSeconds = 0,
      }) =>
          repo.insert(Recording(
            id: id,
            source: source,
            audioPath: '${tempDir.path}/$id.bin',
            recordedAt: t0.add(Duration(seconds: recordedOffsetSeconds)),
            createdAt: t0,
            state: state,
            isHeld: held,
            attempts: attempts,
            audioDeletedAt: audioDeleted ? t0 : null,
          ));

      await seed('sd-captured', RecordingSource.sdcard,
          RecordingState.captured);
      await seed('sd-queued', RecordingSource.sdcard,
          RecordingState.queued,
          recordedOffsetSeconds: 10);
      await seed('sd-failed', RecordingSource.sdcard,
          RecordingState.failed,
          recordedOffsetSeconds: 1);
      await seed('live-failed', RecordingSource.live,
          RecordingState.failed,
          recordedOffsetSeconds: 2);
      // A live row still queued is mid-handoff to the session
      // finalizer: not the router's to take.
      await seed('live-queued', RecordingSource.live,
          RecordingState.queued);
      await seed('live-captured', RecordingSource.live,
          RecordingState.captured);
      await seed('held', RecordingSource.sdcard, RecordingState.captured,
          held: true);
      await seed('capped', RecordingSource.sdcard,
          RecordingState.failed,
          attempts: 5);
      await seed('no-audio', RecordingSource.sdcard,
          RecordingState.captured,
          audioDeleted: true);
      await seed('done', RecordingSource.sdcard, RecordingState.done);

      final drainable = await store.drainableRecordings(maxAttempts: 5);
      expect(
        drainable.map((r) => r.id),
        ['sd-captured', 'sd-failed', 'live-failed', 'sd-queued'],
      );
    });

    test('markFailed keeps the attempt count and markDone clears it',
        () async {
      final bin = File('${tempDir.path}/attempts.bin');
      await bin.writeAsBytes([1]);
      final recording = await store.registerDrainedRecording(
        audioPath: bin.path,
        recordedAt: t0,
      );

      await store.markFailed(recording.id, 'boom', attempts: 2);
      var read = await RecordingRepo(db).byId(recording.id);
      expect(read!.attempts, 2);
      expect(read.stateError, 'boom');

      await store.markDone(recording.id);
      read = await RecordingRepo(db).byId(recording.id);
      expect(read!.attempts, 0);
    });

    test('private and kept marks persist through the store', () async {
      final bin = File('${tempDir.path}/marks.bin');
      await bin.writeAsBytes([1]);
      final recording = await store.registerDrainedRecording(
        audioPath: bin.path,
        recordedAt: t0,
      );

      await store.setPrivate(recording.id, true);
      await store.setKept(recording.id, true);
      final read = await RecordingRepo(db).byId(recording.id);
      expect(read!.isPrivate, isTrue);
      expect(read.isKept, isTrue);
    });
  });

  group('recovery and retention', () {
    test('recoverInterrupted requeues stranded transcriptions', () async {
      final repo = RecordingRepo(db);
      await repo.insert(Recording(
        id: 'r1',
        source: RecordingSource.sdcard,
        audioPath: '/x.bin',
        recordedAt: t0,
        createdAt: t0,
        state: RecordingState.transcribing,
      ));
      await repo.insert(Recording(
        id: 'r2',
        source: RecordingSource.sdcard,
        audioPath: '/y.bin',
        recordedAt: t0,
        createdAt: t0,
        state: RecordingState.captured,
      ));

      expect(await store.recoverInterrupted(), 1);
      expect((await repo.byId('r1'))!.state, RecordingState.queued);
      expect((await repo.byId('r2'))!.state, RecordingState.captured);
    });

    test('retention deletes only expired, transcribed, unheld audio',
        () async {
      final repo = RecordingRepo(db);
      Future<File> audioFile(String name) async {
        final file = File('${tempDir.path}/$name');
        await file.writeAsBytes([1]);
        return file;
      }

      final old = t0.subtract(const Duration(days: 40));
      final expired = await audioFile('expired.wav');
      final held = await audioFile('held.wav');
      final fresh = await audioFile('fresh.wav');
      final untranscribed = await audioFile('raw.wav');

      await repo.insert(Recording(
        id: 'expired',
        source: RecordingSource.live,
        audioPath: expired.path,
        recordedAt: old,
        createdAt: old,
        state: RecordingState.done,
        transcribedAt: old,
      ));
      await repo.insert(Recording(
        id: 'held',
        source: RecordingSource.live,
        audioPath: held.path,
        recordedAt: old,
        createdAt: old,
        state: RecordingState.done,
        transcribedAt: old,
        isHeld: true,
      ));
      await repo.insert(Recording(
        id: 'fresh',
        source: RecordingSource.live,
        audioPath: fresh.path,
        recordedAt: t0,
        createdAt: t0,
        state: RecordingState.done,
        transcribedAt: t0,
      ));
      await repo.insert(Recording(
        id: 'raw',
        source: RecordingSource.sdcard,
        audioPath: untranscribed.path,
        recordedAt: old,
        createdAt: old,
      ));

      final deleted = await store.runRetention(retentionDays: 30, now: t0);
      expect(deleted, 1);
      expect(await expired.exists(), isFalse);
      expect(await held.exists(), isTrue);
      expect(await fresh.exists(), isTrue);
      expect(await untranscribed.exists(), isTrue);

      // The row survives the file, marked with when the audio went.
      final row = await repo.byId('expired');
      expect(row!.audioDeletedAt, t0);
      expect(row.hasAudio, isFalse);

      // A second sweep finds nothing left to do.
      expect(await store.runRetention(retentionDays: 30, now: t0), 0);
    });

    test('retention of zero days keeps everything', () async {
      final repo = RecordingRepo(db);
      final old = t0.subtract(const Duration(days: 400));
      await repo.insert(Recording(
        id: 'r1',
        source: RecordingSource.live,
        audioPath: '${tempDir.path}/gone.wav',
        recordedAt: old,
        createdAt: old,
        state: RecordingState.done,
        transcribedAt: old,
      ));

      expect(await store.runRetention(retentionDays: 0, now: t0), 0);
      expect((await repo.byId('r1'))!.audioDeletedAt, isNull);
    });

    test('recoverInterrupted parks a held recording instead of '
        'requeueing it', () async {
      final repo = RecordingRepo(db);
      await repo.insert(Recording(
        id: 'held',
        source: RecordingSource.sdcard,
        audioPath: '/held.bin',
        recordedAt: t0,
        createdAt: t0,
        state: RecordingState.transcribing,
        isHeld: true,
      ));
      await repo.insert(Recording(
        id: 'plain',
        source: RecordingSource.sdcard,
        audioPath: '/plain.bin',
        recordedAt: t0,
        createdAt: t0,
        state: RecordingState.transcribing,
      ));

      expect(await store.recoverInterrupted(), 2);
      // Queued would claim the held recording is waiting for a pass
      // that must never run on it; captured is the honest state.
      expect((await repo.byId('held'))!.state, RecordingState.captured);
      expect((await repo.byId('plain'))!.state, RecordingState.queued);
    });
  });

  group('quiet windows', () {
    // Monday 1 January 2024, 09:00–17:00 — a school-hours-shaped
    // window. The store's clock stays at t0 (November 2023) throughout:
    // matching must follow each recording's own recordedAt, never the
    // arrival time.
    final schoolHours = QuietWindow(
      id: 'school',
      days: const {DateTime.monday},
      startMinutes: 9 * 60,
      endMinutes: 17 * 60,
    );

    RecordingStore storeWith(List<QuietWindow> windows) => RecordingStore(
          database: () async => db,
          recordingsDirectory: () async =>
              Directory('${tempDir.path}/recordings'),
          clock: clock,
          quietWindows: () => windows,
          encoderFactory: () async => FakeFrameEncoder(),
        );

    test('a drained recording made inside a window is held on '
        'registration', () async {
      final bin = File('${tempDir.path}/in_window.bin');
      await bin.writeAsBytes([1]);
      final recording = await storeWith([schoolHours])
          .registerDrainedRecording(
        audioPath: bin.path,
        recordedAt: DateTime(2024, 1, 1, 10),
      );

      expect(recording.isHeld, isTrue);
      expect(
        (await RecordingRepo(db).byId(recording.id))!.isHeld,
        isTrue,
      );
    });

    test('a drained recording made outside a window is not held',
        () async {
      final store = storeWith([schoolHours]);
      final bin = File('${tempDir.path}/outside.bin');
      await bin.writeAsBytes([1]);

      // Monday, but after the window ends.
      final evening = await store.registerDrainedRecording(
        audioPath: bin.path,
        recordedAt: DateTime(2024, 1, 1, 20),
      );
      expect(evening.isHeld, isFalse);

      // Inside the hours, but on a day the window does not cover.
      final bin2 = File('${tempDir.path}/outside2.bin');
      await bin2.writeAsBytes([1]);
      final tuesday = await store.registerDrainedRecording(
        audioPath: bin2.path,
        recordedAt: DateTime(2024, 1, 2, 10),
      );
      expect(tuesday.isHeld, isFalse);
    });

    test('a disabled window holds nothing', () async {
      final bin = File('${tempDir.path}/disabled.bin');
      await bin.writeAsBytes([1]);
      final recording = await storeWith([
        schoolHours.copyWith(enabled: false),
      ]).registerDrainedRecording(
        audioPath: bin.path,
        recordedAt: DateTime(2024, 1, 1, 10),
      );

      expect(recording.isHeld, isFalse);
    });

    test('a live capture started inside a window is held at '
        'finalization', () async {
      final store = storeWith([schoolHours]);
      store.captureStarted('c1', DateTime(2024, 1, 1, 10));
      store.captureAudio('c1', pcmSecond());
      store.captureEnded('c1');
      await store.settle('c1');

      final row = await rowFor('c1');
      expect(row!.state, RecordingState.queued);
      expect(row.isHeld, isTrue);
    });

    test('a live capture started outside a window is not held', () async {
      final store = storeWith([schoolHours]);
      store.captureStarted('c1', DateTime(2024, 1, 1, 20));
      store.captureAudio('c1', pcmSecond());
      store.captureEnded('c1');
      await store.settle('c1');

      expect((await rowFor('c1'))!.isHeld, isFalse);
    });

    test('a store with no windows provider never holds', () async {
      // The shared `store` from setUp has no provider: a drain stamped
      // inside what would be a window is not held either.
      final bin = File('${tempDir.path}/no_provider.bin');
      await bin.writeAsBytes([1]);
      final recording = await store.registerDrainedRecording(
        audioPath: bin.path,
        recordedAt: DateTime(2024, 1, 1, 10),
      );

      expect(recording.isHeld, isFalse);
    });

    test('a failing windows provider costs the recording nothing',
        () async {
      final broken = RecordingStore(
        database: () async => db,
        recordingsDirectory: () async =>
            Directory('${tempDir.path}/recordings'),
        clock: clock,
        quietWindows: () => throw StateError('prefs gone'),
      );
      final bin = File('${tempDir.path}/broken.bin');
      await bin.writeAsBytes([1]);

      final recording = await broken.registerDrainedRecording(
        audioPath: bin.path,
        recordedAt: DateTime(2024, 1, 1, 10),
      );

      expect(recording.isHeld, isFalse);
      expect(await RecordingRepo(db).byId(recording.id), isNotNull);
    });
  });
}
