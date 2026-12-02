/// The transcription router (Phase 2): drains stored recordings to a
/// transcription backend under the routing rules, and owns the
/// pipeline-state transitions around the pass.
///
/// The rules (SPEC §6, decisions 1, 2, 5, 6, 7):
///
/// * A drain runs only when the phone is on Wi-Fi or charging —
///   either one suffices. The check is injected; the session wires it
///   to the connectivity and battery plugins.
/// * Held recordings are never sent, full stop. The store's drainable
///   set already excludes them, and [processRecording] checks again —
///   the rule is important enough to hold in both places.
/// * A recording marked private is never uploaded: it routes to the
///   on-device backend whatever the other rules say.
/// * Otherwise the split route applies: kept recordings go to the
///   dedicated transcription model, everything else to the Batch API's
///   general model — but only when a Gemini key is set. With no key,
///   everything routes on-device, so capture and transcription keep
///   working with no key at all.
/// * A failed pass leaves the recording `failed` with its reason and
///   an incremented attempt count, for the *next* drain window. There
///   is no retry loop inside a pass, and at the attempt cap the store
///   stops offering the recording at all.
///
/// Backends arrive through a factory that is handed the recording and
/// its route, because the cloud backends carry a per-recording egress
/// logger: every send is written to the egress log before it happens,
/// and the closure that does it is bound to the recording by the
/// session's wiring, not by the router.
library;

import 'dart:async';
import 'dart:io';

import '../core/log.dart';
import '../core/models.dart';
import '../transcription/transcriber.dart';
import 'conversation_finalizer.dart';
import 'recording_store.dart';
import 'sdcard_import.dart';

const _log = Log('TranscriptionRouter');

/// Where a recording's audio may be transcribed.
enum TranscriptionRoute {
  /// The fork's existing offline backend. Nothing leaves the phone.
  onDevice,

  /// The dedicated transcription model (kept conversations).
  geminiTranscribe,

  /// The Batch API's general model (everything else).
  geminiBatch,
}

/// The pure routing decision, split out so the rules are testable
/// without a drain: private beats everything, no key means on-device,
/// and with a key the kept mark picks the accurate model.
///
/// Held is deliberately not decided here: a held recording is filtered
/// out before routing (the store's drainable set, and the guard in
/// [TranscriptionRouter.processRecording]), because "never sent" is
/// not a route.
TranscriptionRoute routeForRecording(
  Recording recording, {
  required bool hasGeminiKey,
}) {
  if (recording.isPrivate) return TranscriptionRoute.onDevice;
  if (!hasGeminiKey) return TranscriptionRoute.onDevice;
  return recording.isKept
      ? TranscriptionRoute.geminiTranscribe
      : TranscriptionRoute.geminiBatch;
}

/// Builds the backend for one recording on its route. The session
/// implements this over the settings of the moment — the Gemini key
/// may be added or removed while the router lives — and binds the
/// recording's egress logger into the cloud backends it builds.
typedef TranscriptionBackendFactory = FileTranscriber Function(
  Recording recording,
  TranscriptionRoute route,
);

/// Whether a drain may run right now (Wi-Fi or charging, decision 7).
/// Injected so the router never touches a plugin; a check that throws
/// is treated by the router as "conditions not met", the safe side.
typedef DrainConditionsCheck = Future<bool> Function();

/// How many consecutive failed passes a recording gets before the
/// store stops offering it to drains. Mirrors the finalization
/// queue's posture — a cap, then a human — at a smaller number,
/// because each attempt here uploads the whole recording.
const int transcriptionRouterMaxAttempts = 5;

class TranscriptionRouter {
  TranscriptionRouter({
    required RecordingStore store,
    required ConversationFinalizer finalizer,
    required TranscriptionBackendFactory backendFactory,
    required bool Function() hasGeminiKey,
    required DrainConditionsCheck drainConditionsMet,
    required Future<Directory> Function() temporaryDirectory,
    Stream<Object?>? networkRestored,
    FrameDecoder? opusDecoder,
    this.pollInterval = const Duration(minutes: 5),
    this.maxAttempts = transcriptionRouterMaxAttempts,
  })  : _store = store,
        _finalizer = finalizer,
        _backendFactory = backendFactory,
        _hasGeminiKey = hasGeminiKey,
        _drainConditionsMet = drainConditionsMet,
        _temporaryDirectory = temporaryDirectory,
        _networkRestored = networkRestored,
        _opusDecoder = opusDecoder;

  final RecordingStore _store;
  final ConversationFinalizer _finalizer;
  final TranscriptionBackendFactory _backendFactory;
  final bool Function() _hasGeminiKey;
  final DrainConditionsCheck _drainConditionsMet;
  final Future<Directory> Function() _temporaryDirectory;
  final Stream<Object?>? _networkRestored;

  /// Overrides the importer's Opus decoder in tests (the native
  /// library is unavailable under `flutter test`), the same seam the
  /// importer itself exposes. Null in production.
  final FrameDecoder? _opusDecoder;

  /// How often a running router looks for drainable recordings. Five
  /// minutes is deliberately unhurried: drains are background work,
  /// and the network-restored event covers the "just got home" case
  /// without waiting for the timer.
  final Duration pollInterval;

  /// The consecutive-failure cap handed to the store's drainable set.
  final int maxAttempts;

  bool _running = false;
  bool _draining = false;
  Timer? _pollTimer;
  StreamSubscription<Object?>? _networkSubscription;

  bool get isRunning => _running;

  /// Starts the periodic drain and the network-restored trigger, and
  /// runs one drain immediately — the app opening is itself a drain
  /// window if the conditions hold.
  void start() {
    if (_running) return;
    _running = true;
    _networkSubscription = _networkRestored?.listen((_) {
      unawaited(drainOnce());
    });
    _pollTimer = Timer.periodic(pollInterval, (_) {
      unawaited(drainOnce());
    });
    unawaited(drainOnce());
  }

  void stop() {
    _running = false;
    _pollTimer?.cancel();
    _pollTimer = null;
    unawaited(_networkSubscription?.cancel());
    _networkSubscription = null;
  }

  /// One drain pass: while the conditions hold, take the store's
  /// drainable recordings oldest-first and process each. Returns how
  /// many recordings were attempted. A pass already in flight is not
  /// re-entered — the poll timer and the network event can race, and
  /// two passes over the same recording would double-send its audio.
  Future<int> drainOnce() async {
    if (_draining) return 0;
    if (!await _conditionsMet()) return 0;
    _draining = true;
    var attempted = 0;
    try {
      final candidates =
          await _store.drainableRecordings(maxAttempts: maxAttempts);
      for (final recording in candidates) {
        // Conditions can change mid-drain — the charger comes out,
        // the Wi-Fi drops — and the rule is about when audio is sent,
        // so it is re-checked per recording rather than once per pass.
        if (!await _conditionsMet()) break;
        await processRecording(recording);
        attempted++;
      }
    } catch (e) {
      _log.d('drain pass failed: $e');
    } finally {
      _draining = false;
    }
    if (attempted > 0) _log.d('drain attempted $attempted recording(s)');
    return attempted;
  }

  /// The backend [recording] routes to right now, built by the
  /// factory. Exposed so a user-triggered import of a stored recording
  /// (the SD-card page's manual path, through
  /// `SessionController.processLocalAudioFile`) follows the same
  /// routing rules — and the same egress logging — as a drain, rather
  /// than a settings snapshot's idea of a backend. The caller is
  /// responsible for the held gate: this method is never the place a
  /// held recording gets processed, because the manual path refuses
  /// held recordings before it asks for a backend.
  FileTranscriber backendFor(Recording recording) {
    return _backendFactory(
      recording,
      routeForRecording(recording, hasGeminiKey: _hasGeminiKey()),
    );
  }

  /// Transcribes one stored recording through its route, advancing
  /// its row `queued → transcribing → done` (or `failed`, with the
  /// reason kept and the attempt count incremented).
  ///
  /// The decode-and-transcribe work itself is the SD-card importer's:
  /// stored recordings are framed Opus in exactly the format it reads,
  /// and reusing it keeps one decode path, one wall-clock stamping,
  /// and one finalization. The importer is built per recording because
  /// the backend (and its egress logger) is per recording.
  ///
  /// A held recording returns immediately, unsent and untouched — the
  /// second hold on the never-send rule, behind the store's drainable
  /// filter.
  Future<void> processRecording(Recording recording) async {
    if (recording.isHeld) return;
    final route = routeForRecording(
      recording,
      hasGeminiKey: _hasGeminiKey(),
    );
    String? conversationId;
    final decoder = _opusDecoder;
    final importer = SdCardImporter(
      finalizer: _finalizer,
      transcriberFactory: () => _backendFactory(recording, route),
      temporaryDirectory: _temporaryDirectory,
      opusDecoder: decoder ?? decodeOpusFrames,
      onConversationCreated: (id) => conversationId = id,
    );
    await _store.markTranscribing(recording.id);
    try {
      await importer.import(
        recording.audioPath,
        recordedAt: recording.recordedAt,
        conversationId: recording.conversationId,
      );
      await _store.markDone(
        recording.id,
        conversationId: conversationId ?? recording.conversationId,
      );
    } catch (e) {
      await _store.markFailed(
        recording.id,
        e.toString(),
        attempts: recording.attempts + 1,
      );
    }
  }

  Future<bool> _conditionsMet() async {
    try {
      return await _drainConditionsMet();
    } catch (e) {
      _log.d('drain conditions check failed: $e');
      return false;
    }
  }
}
