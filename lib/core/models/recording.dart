/// The stored-recording model: one row per piece of audio the app holds,
/// wherever it came from (Phase 1 of the custom-client spec — storage
/// before transcription).
library;

/// Where a recording's audio came from.
enum RecordingSource {
  /// Captured live by a recording session and written, compressed, to
  /// a framed-Opus file.
  live,

  /// Drained off the pendant's onboard storage by an SD-card sync.
  sdcard;

  /// The value stored in `recordings.source`.
  String get wireName => name;

  /// Parses a stored [wireName]; anything unrecognised is treated as
  /// [live], the older of the two paths.
  static RecordingSource fromWire(String? value) =>
      RecordingSource.values.firstWhere(
        (source) => source.name == value,
        orElse: () => RecordingSource.live,
      );
}

/// The one pipeline every recording moves through, from the design's
/// local store: captured → queued → transcribing → done / failed.
///
/// * [captured] — the audio is on the phone; nothing has processed it.
/// * [queued] — processing was interrupted or is waiting to be picked up.
/// * [transcribing] — a transcription pass is running (or, for a live
///   recording, the finalizer is producing the transcript of record).
/// * [done] — a transcript exists; [Recording.transcribedAt] says when.
/// * [failed] — the last pass failed; [Recording.stateError] says why.
enum RecordingState {
  captured,
  queued,
  transcribing,
  done,
  failed;

  /// The value stored in `recordings.state`.
  String get wireName => name;

  /// Parses a stored [wireName]; anything unrecognised is treated as
  /// [captured], the state that claims the least work was done.
  static RecordingState fromWire(String? value) =>
      RecordingState.values.firstWhere(
        (state) => state.name == value,
        orElse: () => RecordingState.captured,
      );
}

/// One stored recording: the audio file, the conversation it belongs to
/// (once one exists), and where it is in the pipeline.
///
/// The transcript itself is not here — it lives on the conversation, in
/// the one output shape the digest pipeline already eats. This row is the
/// bookkeeping that lets the app prove what audio it holds, what state it
/// is in, and when the raw audio may be deleted under the retention
/// setting.
class Recording {
  Recording({
    required this.id,
    required this.source,
    required this.audioPath,
    required this.recordedAt,
    required this.createdAt,
    this.conversationId,
    this.state = RecordingState.captured,
    this.stateError,
    this.durationSeconds,
    this.sizeBytes,
    this.transcribedAt,
    this.audioDeletedAt,
    this.isHeld = false,
    this.isPrivate = false,
    this.isKept = false,
    this.attempts = 0,
  });

  final String id;

  /// The conversation this recording's transcript belongs to. Null until
  /// finalization (live) or import (SD card) creates one.
  String? conversationId;

  final RecordingSource source;

  /// Absolute path of the audio file on this device.
  final String audioPath;

  /// When the audio was recorded (capture start, or the pendant-side
  /// start recovered from the synced file's name).
  final DateTime recordedAt;

  /// When this row was created — for a drain, the sync time, which can be
  /// long after [recordedAt].
  final DateTime createdAt;

  RecordingState state;
  String? stateError;

  /// Audio length in seconds, when known. A live capture learns it when
  /// the WAV is finalized; a drain estimates it from the transfer.
  double? durationSeconds;

  int? sizeBytes;

  /// When the transcription of record completed. The retention sweep
  /// counts from here, never from [recordedAt].
  DateTime? transcribedAt;

  /// When the raw audio file was deleted by the retention sweep. The row
  /// (and the transcript) are kept; only the audio goes.
  DateTime? audioDeletedAt;

  /// Held audio is never auto-deleted and never sent anywhere. This is
  /// the storage-side half of the quiet-window decision (SPEC §6.5): the
  /// window itself does not exist yet, but a recording marked held is
  /// already honoured by the retention sweep.
  bool isHeld;

  /// Private audio is never sent to a cloud backend (SPEC §6, decision
  /// 6's include/exclude call, made per recording): the transcription
  /// router sends it to the on-device backend instead, whatever the
  /// routing rules say for everything else. Unlike [isHeld] it does not
  /// stop processing — the recording is transcribed, just never uploaded.
  bool isPrivate;

  /// Kept recordings are the ones the user has marked as mattering, and
  /// the routing rules spend the accurate transcription model on them
  /// (SPEC §6, decision 2's split route); everything else takes the
  /// cheap batch route.
  bool isKept;

  /// How many consecutive router passes have failed on this recording.
  /// The router stops picking a recording up at its attempt cap, the
  /// way the finalization queue holds a row at its cap; a successful
  /// pass resets the count to zero.
  int attempts;

  bool get hasAudio => audioDeletedAt == null;

  Map<String, dynamic> toDbRow() => {
        'id': id,
        'conversation_id': conversationId,
        'source': source.wireName,
        'audio_path': audioPath,
        'recorded_at': recordedAt.millisecondsSinceEpoch,
        'created_at': createdAt.millisecondsSinceEpoch,
        'state': state.wireName,
        'state_error': stateError,
        'duration_seconds': durationSeconds,
        'size_bytes': sizeBytes,
        'transcribed_at': transcribedAt?.millisecondsSinceEpoch,
        'audio_deleted_at': audioDeletedAt?.millisecondsSinceEpoch,
        'held': isHeld ? 1 : 0,
        'private': isPrivate ? 1 : 0,
        'kept': isKept ? 1 : 0,
        'attempts': attempts,
      };

  factory Recording.fromDbRow(Map<String, dynamic> row) {
    return Recording(
      id: row['id'] as String,
      conversationId: row['conversation_id'] as String?,
      source: RecordingSource.fromWire(row['source'] as String?),
      audioPath: row['audio_path'] as String,
      recordedAt:
          DateTime.fromMillisecondsSinceEpoch(row['recorded_at'] as int),
      createdAt: DateTime.fromMillisecondsSinceEpoch(row['created_at'] as int),
      state: RecordingState.fromWire(row['state'] as String?),
      stateError: row['state_error'] as String?,
      durationSeconds: (row['duration_seconds'] as num?)?.toDouble(),
      sizeBytes: row['size_bytes'] as int?,
      transcribedAt: row['transcribed_at'] != null
          ? DateTime.fromMillisecondsSinceEpoch(row['transcribed_at'] as int)
          : null,
      audioDeletedAt: row['audio_deleted_at'] != null
          ? DateTime.fromMillisecondsSinceEpoch(row['audio_deleted_at'] as int)
          : null,
      isHeld: (row['held'] as int? ?? 0) != 0,
      isPrivate: (row['private'] as int? ?? 0) != 0,
      isKept: (row['kept'] as int? ?? 0) != 0,
      attempts: row['attempts'] as int? ?? 0,
    );
  }
}
