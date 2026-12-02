/// The home route's coordinator (Phase 3): uploads encrypted audio
/// to the Drive drop, and polls the results folder for what the home
/// rig transcribed.
///
/// The shape of the pass is deliberately unlike the Gemini routes'.
/// Those are request/response inside one drain; home is a mailbox
/// across two: this class uploads during one drain window and ingests
/// results during a later one, with the recording's row — its
/// `home_uploaded_at` stamp above all — carrying the state between
/// them, across process deaths. The router owns the pipeline states
/// around the upload; this class owns the Drive contract:
///
/// * Drop folder: `<recording id>.json` (a manifest: what the audio
///   is, when it was recorded, how it is encrypted) and
///   `<recording id>.age` (the stored framed-Opus file, age-encrypted
///   to the rig's recipient — uploaded as stored, never decoded to
///   WAV on the phone). The manifest goes first; the rig treats a
///   pair as complete only when both are present.
/// * Results folder: `<recording id>.status.json` (the rig's progress
///   and, on failure, its reason) and `<recording id>.result.json`
///   (the transcript, in the one output shape). The phone ingests a
///   result into a finalized conversation exactly the way the SD-card
///   importer does, then deletes the results files it consumed. The
///   drop files are the rig's to clean, under its own retention rule.
///
/// Every upload is written to the egress log *before* it happens,
/// through the same per-recording logger the Gemini backends use: a
/// logger that throws aborts the upload unsent (design principle 2).
/// Downloads are not egress and are not logged.
///
/// The contract in this file is the contract `home-pipeline/` (the
/// rig side, in this repo) implements; the file names and JSON shapes
/// must move together or not at all.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../core/clock.dart';
import '../core/ids.dart';
import '../core/log.dart';
import '../core/models.dart';
import '../services/age_encryptor.dart';
import '../services/drive_drop_client.dart';
import '../transcription/gemini_api.dart' show GeminiSendLogger;
import 'conversation_finalizer.dart';
import 'recording_store.dart';
import 'sdcard_import.dart' show stampSegmentsWallClock;

const _log = Log('HomeTranscription');

/// The placeholder title a home-ingested conversation carries until
/// summarisation replaces it — the SD-card importer's pattern.
const String homeConversationTitle = 'Home Recording';

/// The egress destination name home sends are logged under.
const String homeEgressDestination = 'drive-drop';

// === The Drive contract: file names ===

/// The encrypted audio's name in the drop folder.
String homeAudioFileName(String recordingId) => '$recordingId.age';

/// The manifest's name in the drop folder.
String homeManifestFileName(String recordingId) => '$recordingId.json';

/// The transcript's name in the results folder.
String homeResultFileName(String recordingId) => '$recordingId.result.json';

/// The rig's progress/failure file name in the results folder.
String homeStatusFileName(String recordingId) => '$recordingId.status.json';

// === The Drive contract: manifest ===

/// Builds the manifest that accompanies one uploaded recording. The
/// rig reads it *before* decrypting: it says what the audio is (the
/// stored framing, not a WAV), when it was recorded (the digest and
/// the conversation both key off the recording's own time), and how
/// it is encrypted. Pure, so the shape is testable byte for byte.
Uint8List buildHomeManifest(Recording recording) {
  final manifest = <String, Object?>{
    'version': 1,
    'recording_id': recording.id,
    'recorded_at_ms': recording.recordedAt.millisecondsSinceEpoch,
    'duration_seconds': recording.durationSeconds,
    'format': 'opus-framed',
    'sample_rate': 16000,
    'channels': 1,
    'encryption': 'age-x25519',
  };
  return Uint8List.fromList(utf8.encode(jsonEncode(manifest)));
}

// === The Drive contract: results ===

/// A parsed home result: either the transcript's segments, or the
/// failure the rig reported. Parsing is defensive in the Gemini
/// parser's posture — a malformed file throws [FormatException] and
/// the recording fails with that reason rather than storing a guess.
class HomeResult {
  HomeResult.done(this.segments) : error = null;
  HomeResult.failed(this.error) : segments = null;

  final List<TranscriptSegment>? segments;
  final String? error;

  bool get isDone => segments != null;
}

/// Parses a `<id>.result.json` body. The segments are the one output
/// shape — the same keys `TranscriptSegment.toJson` writes — so a
/// segment round-trips through this file unchanged.
HomeResult parseHomeResult(Uint8List bytes) {
  final decoded = jsonDecode(utf8.decode(bytes));
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('home result is not a JSON object');
  }
  final status = decoded['status'] as String?;
  if (status == 'failed') {
    final error = decoded['error'] as String?;
    return HomeResult.failed(
      error == null || error.isEmpty ? 'Home transcription failed' : error,
    );
  }
  if (status != 'done') {
    throw FormatException('home result has unknown status: $status');
  }
  final rawSegments = decoded['segments'];
  if (rawSegments is! List) {
    throw const FormatException('home result has no segments list');
  }
  final segments = <TranscriptSegment>[];
  for (final raw in rawSegments) {
    if (raw is! Map) {
      throw const FormatException('home result segment is not an object');
    }
    segments.add(
      TranscriptSegment.fromJson(Map<String, dynamic>.from(raw)),
    );
  }
  return HomeResult.done(segments);
}

/// The failure reason in a `<id>.status.json` body, or null when the
/// status does not report a failure (still working, or a shape this
/// build does not understand — both mean "keep waiting").
String? homeStatusFailure(Uint8List bytes) {
  try {
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map<String, dynamic>) return null;
    if (decoded['state'] != 'failed') return null;
    final error = decoded['error'] as String?;
    return error == null || error.isEmpty
        ? 'Home transcription failed'
        : error;
  } catch (_) {
    return null;
  }
}

/// What one upload attempt did.
enum HomeUploadOutcome {
  /// The encrypted audio and manifest are in the drop.
  uploaded,

  /// The recording was already uploaded; nothing was sent.
  alreadyUploaded,
}

/// Uploads home-bound recordings and ingests their results. Built by
/// the session with the settings of the moment behind providers, the
/// same pattern the router's other wiring uses: the recipient key or
/// folder ids can change while this object lives.
class HomeTranscriptionCoordinator {
  HomeTranscriptionCoordinator({
    required RecordingStore store,
    required DriveDropClient client,
    required HomeAudioEncryptor encryptor,
    required ConversationFinalizer finalizer,
    required GeminiSendLogger Function(Recording recording) sendLoggerFor,
    required String Function() recipientPublicKey,
    required String Function() dropFolderId,
    required String Function() resultsFolderId,
    IdGenerator? ids,
    Clock clock = const SystemClock(),
  })  : _store = store,
        _client = client,
        _encryptor = encryptor,
        _finalizer = finalizer,
        _sendLoggerFor = sendLoggerFor,
        _recipientPublicKey = recipientPublicKey,
        _dropFolderId = dropFolderId,
        _resultsFolderId = resultsFolderId,
        _ids = ids ?? UuidIdGenerator(),
        _clock = clock;

  final RecordingStore _store;
  final DriveDropClient _client;
  final HomeAudioEncryptor _encryptor;
  final ConversationFinalizer _finalizer;
  final GeminiSendLogger Function(Recording recording) _sendLoggerFor;
  final String Function() _recipientPublicKey;
  final String Function() _dropFolderId;
  final String Function() _resultsFolderId;
  final IdGenerator _ids;
  final Clock _clock;

  /// Uploads [recording]'s stored audio, encrypted, to the drop.
  ///
  /// Throws on any failure — missing file, encryption, egress log, or
  /// Drive — and the router turns the throw into the recording's
  /// failed state with the reason kept. A held recording is refused
  /// here as well as in the router: "never sent anywhere" includes
  /// home, and the rule is held in both places on purpose.
  Future<HomeUploadOutcome> uploadRecording(Recording recording) async {
    if (recording.isHeld) return HomeUploadOutcome.alreadyUploaded;
    if (recording.homeUploadedAt != null) {
      return HomeUploadOutcome.alreadyUploaded;
    }
    final file = File(recording.audioPath);
    if (!await file.exists()) {
      throw StateError('Stored audio is missing: ${recording.audioPath}');
    }
    final plain = await file.readAsBytes();
    final encrypted = await _encryptor(plain, _recipientPublicKey());
    final manifest = buildHomeManifest(recording);
    final log = _sendLoggerFor(recording);
    final folder = _dropFolderId();
    await log(
      destination: homeEgressDestination,
      kind: 'manifest',
      byteCount: manifest.length,
      note: 'home route manifest',
    );
    await _client.upload(
      folderId: folder,
      name: homeManifestFileName(recording.id),
      bytes: manifest,
      contentType: 'application/json',
    );
    await log(
      destination: homeEgressDestination,
      kind: 'audio',
      byteCount: encrypted.length,
      note: 'home route, age-encrypted framed Opus',
    );
    await _client.upload(
      folderId: folder,
      name: homeAudioFileName(recording.id),
      bytes: encrypted,
      contentType: 'application/octet-stream',
    );
    final now = _clock.now();
    await _store.markHomeUploaded(recording.id, now);
    recording.homeUploadedAt = now;
    return HomeUploadOutcome.uploaded;
  }

  /// One results poll: for every recording the store says is awaiting
  /// a home result, look in the results folder and resolve what is
  /// there. Returns how many recordings resolved (done or failed).
  ///
  /// Transport trouble (Drive unreachable, a download failing) never
  /// burns a recording's attempt count — the recording waits for the
  /// next poll, because the failure is about Drive, not about it.
  /// Failures the rig reported, and result files that cannot be
  /// parsed, do count: they are about the recording, and the store's
  /// cap is what keeps a poisoned result from being retried forever.
  Future<int> pollResults({required int maxAttempts}) async {
    final awaiting = await _store.awaitingHomeResults(
      maxAttempts: maxAttempts,
    );
    if (awaiting.isEmpty) return 0;
    final List<DriveFileRef> files;
    try {
      files = await _client.listByPrefix(_resultsFolderId(), '');
    } catch (e) {
      _log.d('home results listing failed: $e');
      return 0;
    }
    final byName = {for (final file in files) file.name: file};
    var resolved = 0;
    for (final recording in awaiting) {
      if (await _resolveOne(recording, byName)) resolved++;
    }
    if (resolved > 0) _log.d('home results resolved $resolved recording(s)');
    return resolved;
  }

  /// Resolves one awaiting recording against the results listing.
  /// True when the recording reached a terminal state this poll.
  Future<bool> _resolveOne(
    Recording recording,
    Map<String, DriveFileRef> byName,
  ) async {
    final resultFile = byName[homeResultFileName(recording.id)];
    if (resultFile != null) {
      final Uint8List bytes;
      try {
        bytes = await _client.download(resultFile.id);
      } catch (e) {
        _log.d('home result download failed for ${recording.id}: $e');
        return false;
      }
      final HomeResult result;
      try {
        result = parseHomeResult(bytes);
      } catch (e) {
        await _store.markFailed(
          recording.id,
          'Home result could not be parsed: $e',
          attempts: recording.attempts + 1,
        );
        return true;
      }
      if (!result.isDone) {
        await _store.markFailed(
          recording.id,
          result.error!,
          attempts: recording.attempts + 1,
        );
        await _deleteQuietly(resultFile);
        return true;
      }
      final segments = result.segments!;
      if (segments.isEmpty) {
        await _store.markFailed(
          recording.id,
          'Home transcription produced no speech',
          attempts: recording.attempts +  1,
        );
        await _deleteQuietly(resultFile);
        return true;
      }
      final stamped = stampSegmentsWallClock(segments, recording.recordedAt);
      final conversation = Conversation(
        id: recording.conversationId ?? _ids.newId(),
        createdAt: recording.recordedAt,
        title: homeConversationTitle,
        segments: stamped,
      );
      await _finalizer.finalize(conversation);
      await _store.markDone(recording.id, conversationId: conversation.id);
      await _deleteQuietly(resultFile);
      final statusFile = byName[homeStatusFileName(recording.id)];
      if (statusFile != null) await _deleteQuietly(statusFile);
      return true;
    }

    final statusFile = byName[homeStatusFileName(recording.id)];
    if (statusFile != null) {
      final Uint8List bytes;
      try {
        bytes = await _client.download(statusFile.id);
      } catch (e) {
        _log.d('home status download failed for ${recording.id}: $e');
        return false;
      }
      final failure = homeStatusFailure(bytes);
      if (failure != null) {
        await _store.markFailed(
          recording.id,
          failure,
          attempts: recording.attempts + 1,
        );
        await _deleteQuietly(statusFile);
        return true;
      }
    }
    return false;
  }

  /// Best-effort cleanup of a consumed results file. The transcript
  /// is already stored by the time this runs; a delete that fails
  /// leaves a file the next poll re-reads and re-resolves to the same
  /// end state (finalize replaces, markDone is a stamp), so it is
  /// logged, never thrown.
  Future<void> _deleteQuietly(DriveFileRef file) async {
    try {
      await _client.delete(file.id);
    } catch (e) {
      _log.d('could not delete consumed Drive file ${file.name}: $e');
    }
  }
}
