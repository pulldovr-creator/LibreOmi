import 'package:flutter_test/flutter_test.dart';

import 'package:libreomi/core/models.dart';
import 'package:libreomi/data/recording_repo.dart';

import 'test_db.dart';

void main() {
  useFfiDatabaseFactory();

  Recording makeRecording({
    required String id,
    String? conversationId,
    RecordingSource source = RecordingSource.live,
    String audioPath = '/recordings/a.wav',
    RecordingState state = RecordingState.captured,
    bool held = false,
  }) {
    return Recording(
      id: id,
      conversationId: conversationId,
      source: source,
      audioPath: audioPath,
      recordedAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
      createdAt: DateTime.fromMillisecondsSinceEpoch(1700000001000),
      state: state,
      isHeld: held,
    );
  }

  group('RecordingRepo', () {
    test('round trips a recording', () async {
      final db = await openTestDb();
      final repo = RecordingRepo(db);
      final recording = makeRecording(id: 'r1', conversationId: 'c1');

      await repo.insert(recording);
      final read = await repo.byId('r1');

      expect(read, isNotNull);
      expect(read!.conversationId, 'c1');
      expect(read.source, RecordingSource.live);
      expect(read.audioPath, '/recordings/a.wav');
      expect(read.state, RecordingState.captured);
      expect(read.isHeld, isFalse);
      expect(read.hasAudio, isTrue);
    });

    test('looks up by conversation id and by audio path', () async {
      final db = await openTestDb();
      final repo = RecordingRepo(db);
      await repo.insert(makeRecording(
        id: 'r1',
        conversationId: 'c1',
        source: RecordingSource.sdcard,
        audioPath: '/sdcard/x.bin',
      ));

      expect((await repo.byConversationId('c1'))?.id, 'r1');
      expect((await repo.byAudioPath('/sdcard/x.bin'))?.id, 'r1');
      expect(await repo.byConversationId('missing'), isNull);
      expect(await repo.byAudioPath('missing'), isNull);
    });

    test('updateState touches only the named columns', () async {
      final db = await openTestDb();
      final repo = RecordingRepo(db);
      await repo.insert(makeRecording(id: 'r1'));

      final at = DateTime.fromMillisecondsSinceEpoch(1700003600000);
      await repo.updateState(
        'r1',
        RecordingState.done,
        transcribedAt: at,
        durationSeconds: 42.5,
        sizeBytes: 1234,
      );
      var read = await repo.byId('r1');
      expect(read!.state, RecordingState.done);
      expect(read.transcribedAt, at);
      expect(read.durationSeconds, 42.5);
      expect(read.sizeBytes, 1234);
      expect(read.stateError, isNull);

      await repo.updateState('r1', RecordingState.failed,
          stateError: 'worker died');
      read = await repo.byId('r1');
      expect(read!.state, RecordingState.failed);
      expect(read.stateError, 'worker died');
      // The earlier transcription stamp survives a later state change.
      expect(read.transcribedAt, at);

      await repo.updateState('r1', RecordingState.queued,
          clearStateError: true);
      read = await repo.byId('r1');
      expect(read!.stateError, isNull);
    });

    test('inState returns matching rows oldest first', () async {
      final db = await openTestDb();
      final repo = RecordingRepo(db);
      await repo.insert(makeRecording(id: 'r1'));
      await repo.insert(makeRecording(
        id: 'r2',
        state: RecordingState.transcribing,
      ));
      await repo.insert(makeRecording(id: 'r3'));

      final captured = await repo.inState(RecordingState.captured);
      expect(captured.map((r) => r.id), ['r1', 'r3']);
    });

    test('held and audio-deleted flags round trip', () async {
      final db = await openTestDb();
      final repo = RecordingRepo(db);
      await repo.insert(makeRecording(id: 'r1'));

      await repo.setHeld('r1', true);
      var read = await repo.byId('r1');
      expect(read!.isHeld, isTrue);

      final at = DateTime.fromMillisecondsSinceEpoch(1700100000000);
      await repo.markAudioDeleted('r1', at);
      read = await repo.byId('r1');
      expect(read!.audioDeletedAt, at);
      expect(read.hasAudio, isFalse);
    });

    test('private, kept and attempts round trip', () async {
      final db = await openTestDb();
      final repo = RecordingRepo(db);
      await repo.insert(makeRecording(id: 'r1'));

      var read = await repo.byId('r1');
      expect(read!.isPrivate, isFalse);
      expect(read.isKept, isFalse);
      expect(read.attempts, 0);

      await repo.setPrivate('r1', true);
      await repo.setKept('r1', true);
      await repo.updateState('r1', RecordingState.failed, attempts: 3);

      read = await repo.byId('r1');
      expect(read!.isPrivate, isTrue);
      expect(read.isKept, isTrue);
      expect(read.attempts, 3);

      await repo.setPrivate('r1', false);
      await repo.setKept('r1', false);
      read = await repo.byId('r1');
      expect(read!.isPrivate, isFalse);
      expect(read.isKept, isFalse);
    });

    test('private destination and the home upload stamp round trip',
        () async {
      final db = await openTestDb();
      final repo = RecordingRepo(db);
      await repo.insert(makeRecording(id: 'r1'));

      var read = await repo.byId('r1');
      expect(read!.privateDestination, PrivateDestination.onDevice);
      expect(read.homeUploadedAt, isNull);

      await repo.setPrivateDestination('r1', PrivateDestination.home);
      final at = DateTime.fromMillisecondsSinceEpoch(1700100000000);
      await repo.markHomeUploaded('r1', at);

      read = await repo.byId('r1');
      expect(read!.privateDestination, PrivateDestination.home);
      expect(read.homeUploadedAt, at);
    });

    test('awaitingHomeResults returns only the outstanding set',
        () async {
      final db = await openTestDb();
      final repo = RecordingRepo(db);
      final at = DateTime.fromMillisecondsSinceEpoch(1700100000000);
      // Uploaded and waiting: in the set.
      await repo.insert(makeRecording(id: 'waiting'));
      await repo.markHomeUploaded('waiting', at);
      // Uploaded but done: out.
      await repo.insert(makeRecording(id: 'done'));
      await repo.markHomeUploaded('done', at);
      await repo.updateState('done', RecordingState.done);
      // Uploaded but held: out — held is never resolved by a poll.
      await repo.insert(makeRecording(id: 'held', held: true));
      await repo.markHomeUploaded('held', at);
      // Uploaded but at the failure cap: out.
      await repo.insert(makeRecording(id: 'capped'));
      await repo.markHomeUploaded('capped', at);
      await repo.updateState(
        'capped',
        RecordingState.failed,
        attempts: 5,
      );
      // Never uploaded: out.
      await repo.insert(makeRecording(id: 'never'));

      final awaiting = await repo.awaitingHomeResults(maxAttempts: 5);
      expect(awaiting.map((r) => r.id), ['waiting']);
    });

    test('an unknown stored state parses as captured', () async {
      final db = await openTestDb();
      final repo = RecordingRepo(db);
      await repo.insert(makeRecording(id: 'r1'));
      await db.update(
        'recordings',
        {'state': 'some-future-state'},
        where: 'id = ?',
        whereArgs: ['r1'],
      );

      expect((await repo.byId('r1'))!.state, RecordingState.captured);
    });
  });
}
