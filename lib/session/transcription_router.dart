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
/// * A recording marked private is never uploaded to a cloud: it
///   routes to a non-cloud destination instead — the on-device
///   backend, or (Phase 3) the home rig via the Drive drop when the
///   recording's private destination is home and the home system is
///   configured. Unconfigured home falls back to on-device: the
///   mark's promise is "never cloud", not "home or nothing".
/// * Otherwise the split route applies: kept recordings go to the
///   dedicated transcription model, everything else to the Batch API's
///   general model — but only when a Gemini key is set. With no key,
///   everything routes on-device, so capture and transcription keep
///   working with no key at all.
/// * The home route is asynchronous in a way the others are not: a
///   drain uploads the recording and the row stays `transcribing`
///   until a later drain's results poll ingests what the rig wrote
///   back. The home coordinator owns that half; the router owns the
///   states around both halves, like every other route.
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
import 'home_transcription.dart';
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

  /// The home rig, via the Drive drop (Phase 3): a private recording
  /// whose destination is home. Not a [FileTranscriber] route — the
  /// pass is an upload now and a result in a later drain — so the
  /// router hands these to the home coordinator instead of the
  /// backend factory.
  home,
}

/// The pure routing decision, split out so the rules are testable
/// without a drain: private beats everything (to its chosen non-cloud
/// destination), no key means on-device, and with a key the kept mark
/// picks the accurate model.
///
/// Held is deliberately not decided here: a held recording is filtered
/// out before routing (the store's drainable set, and the guard in
/// [TranscriptionRouter.processRecording]), because "never sent" is
/// not a route.
TranscriptionRoute routeForRecording(
  Recording recording, {
  required bool hasGeminiKey,
  bool homeConfigured = false,
}) {
  if (recording.isPrivate) {
    if (recording.privateDestination == PrivateDestination.home &&
        homeConfigured) {
      return TranscriptionRoute.home;
    }
    return TranscriptionRoute.onDevice;
  }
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
    HomeTranscriptionCoordinator? homeCoordinator,
    bool Function()? homeConfigured,
    this.pollInterval = const Duration(minutes: 5),
    this.maxAttempts = transcriptionRouterMaxAttempts,
  })  : _store = store,
        _finalizer = finalizer,
        _backendFactory = backendFactory,
        _hasGeminiKey = hasGeminiKey,
        _drainConditionsMet = drainConditionsMet,
        _temporaryDirectory = temporaryDirectory,
        _networkRestored = networkRestored,
        _opusDecoder = opusDecoder,
        _homeCoordinator = homeCoordinator,
        _homeConfigured = homeConfigured ?? (() => false);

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

  /// The home route's coordinator (Phase 3), or null when no home
  /// system is wired — home-destined recordings then fall back to the
  /// on-device backend, never to a cloud.
  final HomeTranscriptionCoordinator? _homeCoordinator;

  /// Whether the home system is configured (recipient key + both
  /// Drive folders) at the moment of asking. Behind a provider
  /// because setup can complete while this router lives.
  final bool Function() _homeConfigured;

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
      // The home results poll rides the same pass and the same
      // conditions: it is Drive traffic too, and polling anywhere
      // else would need its own scheduler. A poll failure is logged
      // and swallowed — it must never fail the drain that carried it.
      final coordinator = _homeCoordinator;
      if (coordinator != null) {
        try {
          await coordinator.pollResults(maxAttempts: maxAttempts);
        } catch (e) {
          _log.d('home results poll failed: $e');
        }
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
  ///
  /// The home route has no backend to build: its answer comes back in
  /// a later drain, which is not "transcribe now". A manual transcribe
  /// of a home-destined recording therefore runs on-device — asking
  /// for it now means wanting it now, and the private mark's promise
  /// is only "never cloud", which on-device keeps.
  FileTranscriber backendFor(Recording recording) {
    var route = routeForRecording(
      recording,
      hasGeminiKey: _hasGeminiKey(),
      homeConfigured: _homeConfigured(),
    );
    if (route == TranscriptionRoute.home) {
      route = TranscriptionRoute.onDevice;
    }
    return _backendFactory(recording, route);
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
  ///
  /// A home-routed recording takes the coordinator branch instead of
  /// the importer: the pass uploads it (egress-logged first) and the
  /// row stays `transcribing` — the drain's results poll is what
  /// finishes it, in this drain or a later one. An upload failure is a
  /// failure like any other: reason kept, attempt counted.
  Future<void> processRecording(Recording recording) async {
    if (recording.isHeld) return;
    final route = routeForRecording(
      recording,
      hasGeminiKey: _hasGeminiKey(),
      homeConfigured: _homeConfigured(),
    );
    if (route == TranscriptionRoute.home) {
      final coordinator = _homeCoordinator;
      if (coordinator != null) {
        await _store.markTranscribing(recording.id);
        try {
          await coordinator.uploadRecording(recording);
        } catch (e) {
          await _store.markFailed(
            recording.id,
            e.toString(),
            attempts: recording.attempts + 1,
          );
        }
        return;
      }
    }
    final backendRoute = route == TranscriptionRoute.home
        ? TranscriptionRoute.onDevice
        : route;
    String? conversationId;
    final decoder = _opusDecoder;
    final importer = SdCardImporter(
      finalizer: _finalizer,
      transcriberFactory: () => _backendFactory(recording, backendRoute),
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
