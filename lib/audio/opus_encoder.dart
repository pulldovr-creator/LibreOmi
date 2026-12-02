// The `lib/audio/` face of [OpusEncoderService].
//
// The service itself still lives under `lib/services/`, like the
// decoder's (see `opus_decoder.dart`); this wrapper lets `lib/audio/`
// and `lib/session/` code depend on the [OpusFrameEncoder] name without
// reaching into `lib/services/` directly.
import 'dart:typed_data';

import '../services/opus_encoder_service.dart';

/// Samples in one encoded frame: 20 ms at the app's 16 kHz. Opus only
/// encodes whole frames of a fixed duration, and 20 ms is the frame
/// the wearable itself sends, so stored packets line up with the ones
/// the SD-card path already writes.
const int opusFrameSamples = 320;

/// Bytes in one frame of the PCM16 the encoder consumes.
const int opusFrameBytes = opusFrameSamples * 2;

/// Encodes PCM16 frames into Opus packets, one packet per frame.
///
/// The recording store depends on this interface rather than on the
/// concrete encoder so a test can substitute a deterministic fake and
/// never load the native library.
abstract class OpusFrameEncoder {
  /// Encodes [frameSamples] — exactly [opusFrameSamples] samples of
  /// 16 kHz mono PCM16 — into one Opus packet. Null when the frame
  /// could not be encoded.
  Uint8List? encode(Int16List frameSamples);

  /// Releases the encoder. No [encode] call may follow.
  void dispose();
}

/// The `lib/audio/` face of [OpusEncoderService]; see the file comment
/// above.
class OpusEncoder implements OpusFrameEncoder {
  OpusEncoder([OpusEncoderService? service])
      : _service = service ?? OpusEncoderService();

  final OpusEncoderService _service;

  bool get isInitialized => _service.isInitialized;

  Future<void> initialize() => _service.initialize();

  @override
  Uint8List? encode(Int16List frameSamples) => _service.encode(frameSamples);

  @override
  void dispose() => _service.dispose();
}
