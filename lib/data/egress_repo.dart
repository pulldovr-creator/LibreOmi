/// Table access for the `egress_log` (Phase 1: egress is explicit and
/// logged — design principle 2).
///
/// Every byte that leaves the phone is supposed to be written here
/// *before* it is sent: what left, where to, when, how big. The Phase 1
/// pipeline sends nothing — stored recordings are transcribed from files
/// on the device and the router that will use this log arrives in
/// Phase 2 — so a healthy Phase 1 install's log is empty, and the Privacy
/// screen shows exactly that.
library;

import 'package:sqflite/sqflite.dart';

/// One row of `egress_log`.
class EgressEntry {
  EgressEntry({
    required this.id,
    required this.occurredAt,
    required this.destination,
    required this.kind,
    required this.byteCount,
    this.recordingId,
    this.note,
  });

  final String id;

  /// When the send happened (the log row is written just before it).
  final DateTime occurredAt;

  /// Where the bytes went, in the sender's own terms (`gemini-batch`,
  /// `drive-drop`, …). Free text on purpose: the router that writes these
  /// rows does not exist yet, and a closed enum would have to guess its
  /// vocabulary.
  final String destination;

  /// What kind of thing left (`audio`, `transcript`, …).
  final String kind;

  final int byteCount;

  /// The recording the bytes belonged to, when there is one.
  final String? recordingId;

  final String? note;

  factory EgressEntry.fromRow(Map<String, Object?> row) {
    return EgressEntry(
      id: row['id'] as String,
      occurredAt:
          DateTime.fromMillisecondsSinceEpoch(row['occurred_at'] as int),
      destination: row['destination'] as String,
      kind: row['kind'] as String,
      byteCount: row['byte_count'] as int,
      recordingId: row['recording_id'] as String?,
      note: row['note'] as String?,
    );
  }

  Map<String, Object?> toRow() => {
        'id': id,
        'occurred_at': occurredAt.millisecondsSinceEpoch,
        'destination': destination,
        'kind': kind,
        'byte_count': byteCount,
        'recording_id': recordingId,
        'note': note,
      };
}

class EgressRepo {
  EgressRepo(this._db);

  final Database _db;

  Future<void> insert(EgressEntry entry) async {
    await _db.insert('egress_log', entry.toRow());
  }

  /// The most recent entries, newest first.
  Future<List<EgressEntry>> recent({int limit = 200}) async {
    final rows = await _db.query(
      'egress_log',
      orderBy: 'occurred_at DESC, rowid DESC',
      limit: limit,
    );
    return rows.map(EgressEntry.fromRow).toList();
  }

  Future<int> count() async {
    final rows =
        await _db.rawQuery('SELECT COUNT(*) AS c FROM egress_log');
    return (rows.first['c'] as int?) ?? 0;
  }
}
