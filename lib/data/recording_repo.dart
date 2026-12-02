/// Instance repository for the `recordings` table (Phase 1: storage-first
/// capture).
///
/// Policy-free, like the other repositories: which state a recording moves
/// to and when its audio expires are decisions the store and the session
/// make (`session/recording_store.dart`); this class only reads and writes
/// rows.
library;

import 'package:sqflite/sqflite.dart';

import '../core/models.dart';

class RecordingRepo {
  RecordingRepo(this._db);

  final Database _db;

  Future<void> insert(Recording recording) async {
    await _db.insert('recordings', recording.toDbRow());
  }

  Future<Recording?> byId(String id) async {
    final rows = await _db.query(
      'recordings',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return Recording.fromDbRow(rows.first);
  }

  Future<Recording?> byConversationId(String conversationId) async {
    final rows = await _db.query(
      'recordings',
      where: 'conversation_id = ?',
      whereArgs: [conversationId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return Recording.fromDbRow(rows.first);
  }

  Future<Recording?> byAudioPath(String audioPath) async {
    final rows = await _db.query(
      'recordings',
      where: 'audio_path = ?',
      whereArgs: [audioPath],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return Recording.fromDbRow(rows.first);
  }

  /// Every recording, newest recording first.
  Future<List<Recording>> all() async {
    final rows = await _db.query('recordings', orderBy: 'recorded_at DESC');
    return rows.map(Recording.fromDbRow).toList();
  }

  /// Recordings currently in [state], oldest first — the order a queue
  /// would pick them up in.
  Future<List<Recording>> inState(RecordingState state) async {
    final rows = await _db.query(
      'recordings',
      where: 'state = ?',
      whereArgs: [state.wireName],
      orderBy: 'created_at ASC',
    );
    return rows.map(Recording.fromDbRow).toList();
  }

  /// Moves one recording to [state]. Only the columns named by the
  /// optional arguments are touched, so a state change cannot clobber a
  /// [transcribedAt] or a file measurement written earlier.
  Future<void> updateState(
    String id,
    RecordingState state, {
    String? stateError,
    bool clearStateError = false,
    DateTime? transcribedAt,
    String? conversationId,
    double? durationSeconds,
    int? sizeBytes,
    int? attempts,
  }) async {
    final values = <String, Object?>{'state': state.wireName};
    if (clearStateError) {
      values['state_error'] = null;
    } else if (stateError != null) {
      values['state_error'] = stateError;
    }
    if (transcribedAt != null) {
      values['transcribed_at'] = transcribedAt.millisecondsSinceEpoch;
    }
    if (conversationId != null) values['conversation_id'] = conversationId;
    if (durationSeconds != null) values['duration_seconds'] = durationSeconds;
    if (sizeBytes != null) values['size_bytes'] = sizeBytes;
    if (attempts != null) values['attempts'] = attempts;
    await _db.update(
      'recordings',
      values,
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<void> setHeld(String id, bool held) async {
    await _db.update(
      'recordings',
      {'held': held ? 1 : 0},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Marks a recording private (never sent to a cloud backend) or
  /// clears the mark. The router reads the flag when it picks a route.
  Future<void> setPrivate(String id, bool isPrivate) async {
    await _db.update(
      'recordings',
      {'private': isPrivate ? 1 : 0},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Marks a recording kept (the accurate-model route) or clears the
  /// mark.
  Future<void> setKept(String id, bool kept) async {
    await _db.update(
      'recordings',
      {'kept': kept ? 1 : 0},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Records that the retention sweep deleted the audio file at [at]. The
  /// row itself is kept, as the record that the audio existed.
  Future<void> markAudioDeleted(String id, DateTime at) async {
    await _db.update(
      'recordings',
      {'audio_deleted_at': at.millisecondsSinceEpoch},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<void> delete(String id) async {
    await _db.delete('recordings', where: 'id = ?', whereArgs: [id]);
  }
}
