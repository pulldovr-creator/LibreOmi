/// Opus encoder service for compressing PCM16 to Opus packets.
///
/// The mirror of [OpusDecoderService]: that one turns the wearable's
/// Opus packets into PCM for transcription, this one turns decoded PCM
/// back into packets so a live capture can be *stored* compressed
/// (Phase 1 follow-up — see `session/recording_store.dart`). Same
/// native library, loaded the same way, so no new dependency is
/// involved.
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:opus_dart/opus_dart.dart';
import 'package:opus_flutter/opus_flutter.dart' as opus_flutter;

class OpusEncoderService {
  SimpleOpusEncoder? _encoder;
  bool _isInitialized = false;

  // The one audio format this app records (see `audio/wav.dart`).
  static const int sampleRate = 16000;
  static const int channels = 1;

  static bool _libraryInitialized = false;

  OpusEncoderService();

  bool get isInitialized => _isInitialized;

  /// Initialize the Opus encoder
  Future<void> initialize() async {
    if (_isInitialized) return;

    try {
      // Initialize opus library (only once per app lifecycle)
      if (!_libraryInitialized) {
        initOpus(await opus_flutter.load());
        _libraryInitialized = true;
      }

      // VOIP application: the stored audio is speech, and libopus tunes
      // its rate for it — measured ~19 kbps for 16 kHz mono speech-like
      // audio, roughly a 13x reduction on the 256 kbps PCM16 it
      // replaces (docs/04 §8).
      _encoder = SimpleOpusEncoder(
        sampleRate: sampleRate,
        channels: channels,
        application: Application.voip,
      );

      _isInitialized = true;
      debugPrint('Opus encoder initialized');
    } catch (e) {
      debugPrint('Failed to initialize Opus encoder: $e');
      rethrow;
    }
  }

  /// Encode one frame of PCM16 samples to an Opus packet.
  /// Returns null if encoding fails.
  Uint8List? encode(Int16List samples) {
    if (!_isInitialized || _encoder == null) {
      debugPrint('Opus encoder not initialized');
      return null;
    }

    try {
      return _encoder!.encode(input: samples);
    } catch (e) {
      debugPrint('Opus encode error: $e');
      return null;
    }
  }

  /// Dispose the encoder
  void dispose() {
    _encoder?.destroy();
    _encoder = null;
    _isInitialized = false;
  }
}
