/// Display text and icons for a recording's pipeline state, shared by
/// the conversations list and the conversation detail page (Phase 1).
library;

import 'package:flutter/material.dart';

import '../core/models.dart';
import '../l10n/l10n.dart';

/// The plain-words label for [state], in the reader's language.
String recordingStateLabel(AppLocalizations l10n, RecordingState state) {
  return switch (state) {
    RecordingState.captured => l10n.conversation_state_captured,
    RecordingState.queued => l10n.conversation_state_queued,
    RecordingState.transcribing => l10n.conversation_state_transcribing,
    RecordingState.done => l10n.conversation_state_done,
    RecordingState.failed => l10n.conversation_state_failed,
  };
}

/// The icon paired with [recordingStateLabel].
IconData recordingStateIcon(RecordingState state) {
  return switch (state) {
    RecordingState.captured => Icons.audio_file_outlined,
    RecordingState.queued => Icons.hourglass_top_outlined,
    RecordingState.transcribing => Icons.transcribe_outlined,
    RecordingState.done => Icons.check_circle_outline,
    RecordingState.failed => Icons.error_outline,
  };
}
