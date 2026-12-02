import 'package:flutter_test/flutter_test.dart';

import 'package:libreomi/data/egress_repo.dart';

import 'test_db.dart';

void main() {
  useFfiDatabaseFactory();

  group('EgressRepo', () {
    test('a fresh log is empty', () async {
      final db = await openTestDb();
      final repo = EgressRepo(db);

      expect(await repo.count(), 0);
      expect(await repo.recent(), isEmpty);
    });

    test('round trips entries, newest first', () async {
      final db = await openTestDb();
      final repo = EgressRepo(db);
      final t0 = DateTime.fromMillisecondsSinceEpoch(1700000000000);

      await repo.insert(EgressEntry(
        id: 'e1',
        occurredAt: t0,
        destination: 'gemini-batch',
        kind: 'audio',
        byteCount: 100,
        recordingId: 'r1',
      ));
      await repo.insert(EgressEntry(
        id: 'e2',
        occurredAt: t0.add(const Duration(minutes: 1)),
        destination: 'drive-drop',
        kind: 'audio',
        byteCount: 200,
        note: 'second',
      ));

      expect(await repo.count(), 2);
      final recent = await repo.recent();
      expect(recent.map((e) => e.id), ['e2', 'e1']);
      expect(recent.last.recordingId, 'r1');
      expect(recent.first.note, 'second');
    });
  });
}
