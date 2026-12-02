/// The local store of the storage-first pipeline (Phase 1): every
/// recording's audio file and its pipeline state, in one place.
///
/// Live capture arrives through [ConversationAudioSink]: the session
/// reports chunks of decoded PCM and this class stores them compressed
/// — Opus packets in the same length-prefixed framing the SD-card path
/// writes, which `session/sdcard_import.dart`'s `readFramedPackets`
/// reads back — under the recordings directory, creating the
/// `recordings` row when the conversation opens and moving it through
/// its states as the session reports the hand-off. Drained pendant
/// recordings enter through [registerDrainedRecording] instead — the
/// sync service already wrote their file, so registration only adds
/// the row.
///
/// Nothing in here ever sends anything anywhere. Transcription backends
/// read the stored files; the router that picks one (and writes the
/// egress log before it sends) is `session/transcription_router.dart`
/// (Phase 2), and this class owns the candidate set it drains —
/// [RecordingStore.drainableRecordings].
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:sqflite/sqflite.dart';

import '../audio/opus_encoder.dart';
import '../audio/wav.dart';
import '../core/clock.dart';
import '../core/ids.dart';
import '../core/log.dart';
import '../core/models.dart';
import '../data/recording_repo.dart';
import 'recording_session.dart';

const _log = Log('RecordingStore');

/// Lazily opens (or returns) the process-wide database, mirroring
/// `ConversationFinalizer`'s typedef of the same shape.
typedef RecordingDatabase = Future<Database> Function();

/// Resolves the directory live-capture audio files are written to.
/// Injectable so tests can point it at a temp directory instead of
/// `path_provider`.
typedef RecordingsDirectory = Future<Directory> Function();

/// Supplies the user's quiet windows (SPEC §6, decision 5) at the
/// moment a recording arrives. A provider rather than a stored list so
/// an edit in Settings applies to the next recording without anything
/// having to be rebuilt. The session layer must not depend on
/// `SettingsService`, so `SessionController` wires this to it.
typedef QuietWindowsProvider = List<QuietWindow> Function();

/// Builds the encoder a live capture compresses its PCM through.
///
/// Nullable so a test can opt out of the native Opus library, which is
/// not available under `flutter test` — the same shape as the session's
/// `OpusDecoderFactory`. In production this never returns null. A
/// capture whose encoder cannot be built stores no audio and loses its
/// row at the hand-off, like a capture that heard nothing: the
/// alternative, silently falling back to uncompressed WAV, would
/// resurrect the storage cost the compressed format exists to remove.
typedef CaptureEncoderFactory = Future<OpusFrameEncoder?> Function();

Future<OpusFrameEncoder?> _realCaptureEncoder() async {
  final encoder = OpusEncoder();
  await encoder.initialize();
  return encoder;
}

/// Writes live captures to disk, registers drained recordings, and owns
/// the pipeline-state transitions and the retention sweep.
class RecordingStore implements ConversationAudioSink {
  RecordingStore({
    required RecordingDatabase database,
    required RecordingsDirectory recordingsDirectory,
    IdGenerator? ids,
    Clock clock = const SystemClock(),
    QuietWindowsProvider? quietWindows,
    CaptureEncoderFactory encoderFactory = _realCaptureEncoder,
  })  : _database = database,
        _recordingsDirectory = recordingsDirectory,
        _ids = ids ?? UuidIdGenerator(),
        _clock = clock,
        _quietWindows = quietWindows,
        _encoderFactory = encoderFactory;

  final RecordingDatabase _database;
  final RecordingsDirectory _recordingsDirectory;
  final IdGenerator _ids;
  final Clock _clock;
  final CaptureEncoderFactory _encoderFactory;

  /// The quiet windows in force, or null when nobody wired any — a
  /// store built without them (every test that predates the setting)
  /// never holds anything.
  final QuietWindowsProvider? _quietWindows;

  /// Whether [recordedAt] falls inside an enabled quiet window, and a
  /// recording stamped then is therefore held on arrival. A provider
  /// that throws must not cost the recording its row, so a failure
  /// reads as "not held" and is logged.
  bool _heldAt(DateTime recordedAt) {
    final provider = _quietWindows;
    if (provider == null) return false;
    try {
      return isQuietTime(recordedAt, provider());
    } catch (e) {
      _log.d('quiet-window check failed: $e');
      return false;
    }
  }

  /// Captures the store knows about, by conversation id. A capture is
  /// entered when it starts and leaves when its transcription resolves
  /// (or when it is discarded) — it stays in the map after its audio ends
  /// so the state updates that follow queue behind the file finalization
  /// instead of racing it. Sink calls for an id that is not here (a
  /// discard after the hand-off, an audio chunk after teardown) are
  /// no-ops, which is what makes the session's call order safe without
  /// the session having to track the store's bookkeeping.
  final Map<String, _LiveCapture> _captures = {};

  /// The tail of the most recently queued capture chain. Kept so
  /// [settle] can await work whose capture has already left [_captures]
  /// (a discard removes its entry before its delete has run).
  Future<void> _lastQueuedWork = Future<void>.value();

  void _enqueue(
    _LiveCapture capture,
    Future<void> Function(_LiveCapture) operation,
  ) {
    capture.enqueue(operation);
    _lastQueuedWork = capture.settled;
  }

  Future<RecordingRepo> _repo() async => RecordingRepo(await _database());

  // === Live capture (ConversationAudioSink) ===

  @override
  void captureStarted(String conversationId, DateTime startedAt) {
    if (_captures.containsKey(conversationId)) return;
    final capture = _LiveCapture(conversationId);
    _captures[conversationId] = capture;
    _enqueue(capture, (capture) async {
      final directory = await _recordingsDirectory();
      await directory.create(recursive: true);
      // The `_opus` in the name is load-bearing: the SD-card import
      // path decides a file's codec from its name (docs/05), and a
      // stored live capture must read as Opus there, exactly like a
      // drained one does.
      capture.audioPath = '${directory.path}/${conversationId}_opus.bin';
      await (await _repo()).insert(Recording(
        id: _ids.newId(),
        conversationId: conversationId,
        source: RecordingSource.live,
        audioPath: capture.audioPath!,
        recordedAt: startedAt,
        createdAt: _clock.now(),
      ));
    });
  }

  @override
  void captureAudio(String conversationId, Uint8List pcm) {
    final capture = _captures[conversationId];
    if (capture == null || capture.ended || pcm.isEmpty) return;
    // Copied: the caller reuses its buffers, and the write happens later.
    final bytes = Uint8List.fromList(pcm);
    _enqueue(capture, (capture) async {
      capture.pcmBytes += bytes.length;
      capture.pending.addAll(bytes);
      // Whole frames only: the encoder takes exactly one frame at a
      // time, so a partial frame waits for the rest of its samples —
      // or for the end-of-capture flush, which pads it.
      while (capture.pending.length >= opusFrameBytes) {
        final frame = capture.pending.sublist(0, opusFrameBytes);
        capture.pending.removeRange(0, opusFrameBytes);
        await _encodeAndWrite(capture, frame);
      }
    });
  }

  @override
  void captureEnded(String conversationId) {
    final capture = _captures[conversationId];
    if (capture == null || capture.ended) return;
    // Marked synchronously, before the queued work runs: a discard that
    // arrives from the session's conversation-clearing path after this
    // point must not mistake the finished capture for an abandoned one.
    capture.ended = true;
    _enqueue(capture, (capture) async {
      await _finishCaptureFile(capture);
      if (capture.packetBytes == 0) {
        // A conversation can finalize with segments but a store that
        // stored no audio (the encoder was unavailable, say). The row
        // without a file would be a lie, so it goes.
        await _deleteCaptureFile(capture);
        final repo = await _repo();
        final row = await repo.byConversationId(conversationId);
        if (row != null) await repo.delete(row.id);
        return;
      }
      final repo = await _repo();
      final row = await repo.byConversationId(conversationId);
      if (row == null) return;
      await repo.updateState(
        row.id,
        RecordingState.queued,
        durationSeconds: capture.pcmBytes / (wavSampleRate * 2),
        sizeBytes: capture.packetBytes,
      );
      // Finalization is the moment a live recording enters the store
      // as a finished piece of audio, so this is where the quiet
      // window is consulted (SPEC §6, decision 5): a capture that
      // started inside an enabled window is held from here on.
      if (!row.isHeld && _heldAt(row.recordedAt)) {
        await repo.setHeld(row.id, true);
      }
    });
  }

  @override
  void captureDiscarded(String conversationId) {
    final capture = _captures[conversationId];
    // An already-ended capture is not discarded: its conversation was
    // handed to the finalizer, and the session clearing its own pointer
    // afterwards is not an abandonment.
    if (capture == null || capture.ended) return;
    _captures.remove(conversationId);
    _enqueue(capture, (capture) async {
      await _closeCaptureFile(capture);
      await _deleteCaptureFile(capture);
      final repo = await _repo();
      final row = await repo.byConversationId(conversationId);
      if (row != null) await repo.delete(row.id);
    });
  }

  @override
  void transcriptionStarted(String conversationId) {
    _updateLiveState(
      conversationId,
      RecordingState.transcribing,
      clearError: true,
    );
  }

  @override
  void transcriptionFinished(String conversationId) {
    _updateLiveState(
      conversationId,
      RecordingState.done,
      transcribedAt: _clock.now(),
      retire: true,
    );
  }

  @override
  void transcriptionFailed(String conversationId, String error) {
    _updateLiveState(
      conversationId,
      RecordingState.failed,
      error: error,
      retire: true,
    );
  }

  /// Applies a state change to a live recording, queued behind the
  /// capture's pending file work when the capture is still known, so an
  /// end-of-capture size update can never land after — and overwrite —
  /// a state written later. When the capture is already gone, the update
  /// runs on its own.
  ///
  /// [retire] drops the capture from the store's map once the update has
  /// run: the transcription outcome is the last thing the session ever
  /// reports for a conversation.
  void _updateLiveState(
    String conversationId,
    RecordingState state, {
    String? error,
    bool clearError = false,
    DateTime? transcribedAt,
    bool retire = false,
  }) {
    Future<void> apply(_LiveCapture? _) async {
      final repo = await _repo();
      final row = await repo.byConversationId(conversationId);
      if (row == null) return;
      await repo.updateState(
        row.id,
        state,
        stateError: error,
        clearStateError: clearError,
        transcribedAt: transcribedAt,
      );
    }

    final capture = _captures[conversationId];
    if (capture != null) {
      _enqueue(capture, apply);
      if (retire) {
        _enqueue(capture, (_) async {
          if (_captures[conversationId] == capture) {
            _captures.remove(conversationId);
          }
        });
      }
    } else {
      unawaited(apply(null).catchError((Object e) {
        _log.d('state update for $conversationId failed: $e');
      }));
    }
  }

  /// Completes when the store's queued capture work has run. The sink
  /// contract is fire-and-forget, so production code never calls this;
  /// it exists so tests (and a future diagnostics screen) can observe
  /// the store without racing its queue.
  Future<void> settle(String conversationId) async {
    final capture = _captures[conversationId];
    if (capture != null) await capture.settled;
    await _lastQueuedWork;
  }

  // === Drained recordings ===

  /// Adds a recording drained off the pendant's onboard storage to the
  /// store. The sync service already wrote the file; this only creates
  /// the row, in [RecordingState.captured]. Idempotent by file path: a
  /// file that is already registered returns its existing row, so a sync
  /// callback that fires twice cannot duplicate the recording.
  Future<Recording> registerDrainedRecording({
    required String audioPath,
    required DateTime recordedAt,
    int? durationSeconds,
  }) async {
    final repo = await _repo();
    final existing = await repo.byAudioPath(audioPath);
    if (existing != null) return existing;

    int? sizeBytes;
    try {
      sizeBytes = (await File(audioPath).stat()).size;
    } catch (e) {
      _log.d('could not stat drained recording $audioPath: $e');
    }

    final recording = Recording(
      id: _ids.newId(),
      source: RecordingSource.sdcard,
      audioPath: audioPath,
      recordedAt: recordedAt,
      createdAt: _clock.now(),
      durationSeconds: durationSeconds?.toDouble(),
      sizeBytes: sizeBytes,
      // The window is matched on when the pendant recorded the audio,
      // never on when the sync happened to land it (SPEC §6, decision
      // 5): a school-hours recording drained in the evening is held.
      isHeld: _heldAt(recordedAt),
    );
    await repo.insert(recording);
    return recording;
  }

  /// The recording registered for [audioPath], if any.
  Future<Recording?> recordingForPath(String audioPath) async =>
      (await _repo()).byAudioPath(audioPath);

  // === State transitions for file-based processing ===

  Future<void> markTranscribing(String recordingId) async {
    await (await _repo()).updateState(
      recordingId,
      RecordingState.transcribing,
      clearStateError: true,
    );
  }

  /// Marks a pass done. A success also clears the transcription
  /// router's failure count — its cap counts *consecutive* failures.
  Future<void> markDone(String recordingId, {String? conversationId}) async {
    await (await _repo()).updateState(
      recordingId,
      RecordingState.done,
      transcribedAt: _clock.now(),
      conversationId: conversationId,
      attempts: 0,
    );
  }

  /// Marks a pass failed, keeping the reason. [attempts], when given,
  /// is the router's new consecutive-failure count for the recording.
  Future<void> markFailed(
    String recordingId,
    String error, {
    int? attempts,
  }) async {
    await (await _repo()).updateState(
      recordingId,
      RecordingState.failed,
      stateError: error,
      attempts: attempts,
    );
  }

  /// Marks a recording held or releases the hold. Held audio is never
  /// auto-deleted by the retention sweep and is never sent anywhere
  /// (SPEC §6, decision 5).
  Future<void> setHeld(String recordingId, bool held) async {
    await (await _repo()).setHeld(recordingId, held);
  }

  /// Marks a recording private or clears the mark. A private recording
  /// is transcribed on-device, never uploaded (the detail page's
  /// toggle, read by the transcription router when it picks a route).
  Future<void> setPrivate(String recordingId, bool isPrivate) async {
    await (await _repo()).setPrivate(recordingId, isPrivate);
  }

  /// Marks a recording kept or clears the mark. A kept recording takes
  /// the accurate-model route when the transcription router drains it
  /// (SPEC §6, decision 2's split).
  Future<void> setKept(String recordingId, bool kept) async {
    await (await _repo()).setKept(recordingId, kept);
  }

  /// Sets a private recording's destination (Phase 3): on-device, or
  /// the home rig via the Drive drop. The detail page's choice, read
  /// by the transcription router alongside the private mark.
  Future<void> setPrivateDestination(
    String recordingId,
    PrivateDestination destination,
  ) async {
    await (await _repo()).setPrivateDestination(recordingId, destination);
  }

  /// Stamps when a recording's encrypted audio reached the Drive drop
  /// (Phase 3). From here the recording is polled for its home result,
  /// never re-uploaded — the stamp survives process death, which the
  /// in-flight upload it records may not have.
  Future<void> markHomeUploaded(String recordingId, DateTime at) async {
    await (await _repo()).markHomeUploaded(recordingId, at);
  }

  /// The recordings still waiting on a home transcription result
  /// (Phase 3): uploaded, unfinished, unheld, under the failure cap.
  /// The router polls the results folder for exactly this set.
  Future<List<Recording>> awaitingHomeResults({
    required int maxAttempts,
  }) async {
    return (await _repo()).awaitingHomeResults(maxAttempts: maxAttempts);
  }

  /// The recordings a transcription drain may pick up, oldest first.
  ///
  /// The rules live here, in one place, so the router has nothing to
  /// re-derive: held recordings are never drained (decision 5 — they
  /// are not sent anywhere, and draining *is* sending on the cloud
  /// routes); a recording whose audio is gone has nothing to
  /// transcribe; one that has failed [maxAttempts] consecutive passes
  /// waits for a human, the way the finalization queue holds a row at
  /// its cap. Of the rest, drained files (`captured`/`queued`) always
  /// qualify, while a live capture qualifies only as a `failed` retry
  /// — a live row in `queued` is mid-handoff to the session finalizer,
  /// and the router must not race it.
  Future<List<Recording>> drainableRecordings({
    required int maxAttempts,
  }) async {
    final repo = await _repo();
    final candidates = [
      ...await repo.inState(RecordingState.captured),
      ...await repo.inState(RecordingState.queued),
      ...await repo.inState(RecordingState.failed),
    ];
    final eligible = candidates.where((recording) {
      if (recording.isHeld) return false;
      if (!recording.hasAudio) return false;
      if (recording.attempts >= maxAttempts) return false;
      if (recording.state == RecordingState.failed) return true;
      return recording.source == RecordingSource.sdcard;
    }).toList();
    eligible.sort((a, b) => a.recordedAt.compareTo(b.recordedAt));
    return eligible;
  }

  // === Startup recovery and retention ===

  /// Moves recordings stranded in [RecordingState.transcribing] back to
  /// [RecordingState.queued]. A process that dies mid-transcription
  /// leaves its row claiming work is happening; at startup nothing is
  /// transcribing yet, so the claim is always stale. Queued is the
  /// honest state: stored, waiting for a processing pass to pick it up.
  ///
  /// A held recording is the exception: it is parked in
  /// [RecordingState.captured] instead. Nothing may pick a held
  /// recording up automatically, and "queued" would claim it is waiting
  /// for exactly that — captured says what is true, that the audio is
  /// on the phone and unprocessed, awaiting the user's review.
  Future<int> recoverInterrupted() async {
    final repo = await _repo();
    final stranded = await repo.inState(RecordingState.transcribing);
    for (final recording in stranded) {
      await repo.updateState(
        recording.id,
        recording.isHeld
            ? RecordingState.captured
            : RecordingState.queued,
        clearStateError: true,
      );
    }
    if (stranded.isNotEmpty) {
      _log.d('recovered ${stranded.length} interrupted transcription(s)');
    }
    return stranded.length;
  }

  /// Deletes the raw audio of recordings transcribed more than
  /// [retentionDays] ago, per the retention setting (SPEC §6, decision
  /// 8). The row and the transcript are kept; only the file goes, and
  /// [Recording.audioDeletedAt] records when. Held recordings and
  /// recordings with no transcription yet are never touched — retention
  /// counts from transcription, not from recording.
  ///
  /// A non-positive [retentionDays] is the setting's "keep forever" and
  /// deletes nothing. Returns how many files were deleted.
  Future<int> runRetention({
    required int retentionDays,
    required DateTime now,
  }) async {
    if (retentionDays <= 0) return 0;
    final cutoff = now.subtract(Duration(days: retentionDays));
    final repo = await _repo();
    var deleted = 0;
    for (final recording in await repo.all()) {
      final transcribedAt = recording.transcribedAt;
      if (transcribedAt == null || transcribedAt.isAfter(cutoff)) continue;
      if (recording.isHeld || !recording.hasAudio) continue;
      try {
        final file = File(recording.audioPath);
        if (await file.exists()) await file.delete();
      } catch (e) {
        _log.d('retention could not delete ${recording.audioPath}: $e');
        continue;
      }
      await repo.markAudioDeleted(recording.id, now);
      deleted++;
    }
    if (deleted > 0) _log.d('retention deleted $deleted audio file(s)');
    return deleted;
  }

  // === Capture file plumbing ===

  /// Encodes one whole frame of PCM and appends it to the capture's
  /// file in the SD-card framing: a 4-byte little-endian length, then
  /// the packet (`docs/05-omi-ble-protocol.md`, "SD card"). The encoder
  /// is built on first use — building it loads the native library,
  /// which capture start must not wait for.
  ///
  /// A frame that cannot be encoded is dropped and the capture is
  /// marked failed: the finalize step then treats it like a capture
  /// that stored nothing rather than keeping a file with a hole in it.
  Future<void> _encodeAndWrite(_LiveCapture capture, List<int> frame) async {
    if (capture.encoderFailed) return;
    capture.encoder ??= await _buildEncoder(capture);
    final encoder = capture.encoder;
    if (encoder == null) return;
    final packet = encoder.encode(_frameSamples(frame));
    if (packet == null) {
      capture.encoderFailed = true;
      _log.d('Opus encode failed for ${capture.conversationId}; '
          'the capture will be stored as no audio');
      return;
    }
    capture.file ??= await _openCaptureFile(capture);
    final length = ByteData(4)..setUint32(0, packet.length, Endian.little);
    await capture.file!.writeFrom(length.buffer.asUint8List());
    await capture.file!.writeFrom(packet);
    capture.packetBytes += 4 + packet.length;
  }

  Future<OpusFrameEncoder?> _buildEncoder(_LiveCapture capture) async {
    try {
      final encoder = await _encoderFactory();
      if (encoder == null) {
        capture.encoderFailed = true;
        _log.d('no Opus encoder available for ${capture.conversationId}; '
            'the capture will be stored as no audio');
      }
      return encoder;
    } catch (e) {
      capture.encoderFailed = true;
      _log.d('Opus encoder setup failed for ${capture.conversationId}: $e');
      return null;
    }
  }

  /// One frame of PCM bytes as the samples the encoder consumes.
  Int16List _frameSamples(List<int> frameBytes) {
    final view = ByteData.sublistView(Uint8List.fromList(frameBytes));
    final samples = Int16List(opusFrameSamples);
    for (var i = 0; i < opusFrameSamples; i++) {
      samples[i] = view.getInt16(i * 2, Endian.little);
    }
    return samples;
  }

  /// Opens the capture's audio file. Nothing is written until the
  /// first frame is encoded: the framed-packet format has no header,
  /// so unlike the WAV this replaces there is no placeholder to
  /// rewrite at the end.
  Future<RandomAccessFile> _openCaptureFile(_LiveCapture capture) async {
    final file = File(capture.audioPath!);
    return file.open(mode: FileMode.write);
  }

  /// Flushes the capture's trailing partial frame, releases the
  /// encoder and closes its file. The tail is zero-padded to a whole
  /// frame — a decoder returns the padding as a breath of silence past
  /// the end of the real audio, and the row's duration, counted from
  /// the unpadded PCM, stays the true length.
  Future<void> _finishCaptureFile(_LiveCapture capture) async {
    if (!capture.encoderFailed && capture.pending.isNotEmpty) {
      final tail = List<int>.filled(opusFrameBytes, 0);
      tail.setRange(0, capture.pending.length, capture.pending);
      capture.pending.clear();
      await _encodeAndWrite(capture, tail);
    }
    await _closeCaptureFile(capture);
  }

  /// Releases the capture's encoder and closes its file without
  /// flushing the partial frame: a discarded capture's tail is not
  /// worth an encode.
  Future<void> _closeCaptureFile(_LiveCapture capture) async {
    capture.encoder?.dispose();
    capture.encoder = null;
    final raf = capture.file;
    if (raf == null) return;
    capture.file = null;
    try {
      await raf.flush();
    } finally {
      await raf.close();
    }
  }

  Future<void> _deleteCaptureFile(_LiveCapture capture) async {
    final path = capture.audioPath;
    if (path == null) return;
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } catch (e) {
      _log.d('could not delete capture file $path: $e');
    }
  }
}

/// One in-flight live capture: the ordered chain of file and database
/// operations the sink calls produce.
///
/// The session's sink calls are synchronous and arrive from the audio
/// callback, so the work they describe has to queue: each operation runs
/// after the previous one, and a failure is logged and swallowed rather
/// than allowed to poison the chain — a store failure must never take
/// the recording session down with it.
class _LiveCapture {
  _LiveCapture(this.conversationId);

  final String conversationId;

  /// Set by the first queued operation, once the recordings directory
  /// has been resolved.
  String? audioPath;

  RandomAccessFile? file;

  /// PCM that has arrived but not yet filled a whole frame. Drained a
  /// frame at a time by `captureAudio`; the remainder is flushed,
  /// zero-padded, by the end-of-capture operation.
  final List<int> pending = [];

  /// Total PCM bytes the session reported, padded tail excluded — the
  /// capture's true duration is counted from this, never from the
  /// encoded file.
  int pcmBytes = 0;

  /// Bytes actually written to the file: framed packets, lengths
  /// included. Zero means nothing was stored, whatever [pcmBytes] says.
  int packetBytes = 0;

  /// The capture's encoder, built lazily by its first whole frame.
  OpusFrameEncoder? encoder;

  /// Set when the encoder could not be built or a frame failed to
  /// encode: the capture stores no audio from that point on.
  bool encoderFailed = false;

  /// Set synchronously by `captureEnded`, ahead of its queued work, so a
  /// discard arriving in the meantime can tell a finished capture from
  /// an abandoned one.
  bool ended = false;

  Future<void> _tail = Future<void>.value();

  void enqueue(Future<void> Function(_LiveCapture) operation) {
    _tail = _tail.then((_) => operation(this)).catchError((Object e) {
      _log.d('capture store operation failed for $conversationId: $e');
    });
  }

  /// Completes when every operation queued so far has run. Tests use it
  /// to observe the store without racing its queue.
  Future<void> get settled => _tail;
}
