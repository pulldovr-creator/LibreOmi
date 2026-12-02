/// Conversation detail page with full transcript
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';
import '../core/models.dart';
import '../controllers/library_controller.dart';
import '../l10n/l10n.dart';
import 'recording_labels.dart';

class ConversationDetailPage extends StatefulWidget {
  final Conversation conversation;

  const ConversationDetailPage({super.key, required this.conversation});

  @override
  State<ConversationDetailPage> createState() => _ConversationDetailPageState();
}

class _ConversationDetailPageState extends State<ConversationDetailPage> {
  String _selectedText = '';

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.conversation.title.isNotEmpty ? widget.conversation.title : l10n.conversationDetail_untitledTitle,
        ),
        actions: [
          if (_selectedText.isNotEmpty)
            IconButton(
              icon: const Icon(Icons.add_circle_outline),
              tooltip: l10n.conversationDetail_addSelectionTooltip,
              onPressed: () => _addAsMemory(context),
            ),
        ],
      ),
      body: SelectionArea(
        onSelectionChanged: (selection) {
          setState(() {
            _selectedText = selection?.plainText ?? '';
          });
        },
        contextMenuBuilder: (context, selectableRegionState) {
          return AdaptiveTextSelectionToolbar.buttonItems(
            anchors: selectableRegionState.contextMenuAnchors,
            buttonItems: [
              ...selectableRegionState.contextMenuButtonItems,
              ContextMenuButtonItem(
                label: l10n.conversationDetail_addAsMemoryMenuItem,
                onPressed: () {
                  ContextMenuController.removeAny();
                  _addAsMemory(context);
                },
              ),
            ],
          );
        },
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Date and Duration
              Row(
                children: [
                  Text(
                    _formatFullDate(l10n, widget.conversation.createdAt),
                    style: TextStyle(color: Colors.grey.shade400),
                  ),
                  if (widget.conversation.duration.inSeconds > 0) ...[
                    Text(' • ', style: TextStyle(color: Colors.grey.shade400)),
                    Icon(Icons.timer_outlined, size: 14, color: Colors.grey.shade400),
                    const SizedBox(width: 2),
                    Text(
                      widget.conversation.formattedDuration,
                      style: TextStyle(color: Colors.grey.shade400),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 16),

              // Recording state (Phase 1): where this conversation's
              // audio is in the pipeline and whether the file is still
              // on the phone. Absent entirely for conversations that
              // predate storage-first capture.
              Consumer<LibraryController>(
                builder: (context, library, _) {
                  final recording =
                      library.recordingFor(widget.conversation.id);
                  if (recording == null) return const SizedBox.shrink();
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: 16,
                          runSpacing: 4,
                          children: [
                            _recordingFact(
                              recordingStateIcon(recording.state),
                              recordingStateLabel(l10n, recording.state),
                              alert: recording.state == RecordingState.failed,
                            ),
                            _recordingFact(
                              recording.hasAudio
                                  ? Icons.smartphone_outlined
                                  : Icons.delete_outline,
                              recording.hasAudio
                                  ? l10n.conversation_recording_audioKept
                                  : l10n.conversation_recording_audioDeleted,
                            ),
                            if (recording.isHeld)
                              _recordingFact(
                                Icons.lock_outline,
                                l10n.conversation_recording_held,
                              ),
                            if (recording.isPrivate &&
                                recording.privateDestination ==
                                    PrivateDestination.home)
                              _recordingFact(
                                Icons.home_outlined,
                                l10n.conversation_recording_privateHome,
                              )
                            else if (recording.isPrivate)
                              _recordingFact(
                                Icons.cloud_off_outlined,
                                l10n.conversation_recording_private,
                              ),
                            if (recording.isKept)
                              _recordingFact(
                                Icons.bookmark_outline,
                                l10n.conversation_recording_kept,
                              ),
                          ],
                        ),
                        // The recording's three marks, each the user's
                        // explicit act: the hold (the manual half of
                        // the quiet-window setting, SPEC §6 decision 5),
                        // private (never uploaded — the router sends it
                        // to the on-device backend instead), and kept
                        // (the accurate-model route, decision 2).
                        Wrap(
                          spacing: 8,
                          children: [
                            TextButton.icon(
                              onPressed: () => library.setRecordingHeld(
                                widget.conversation.id,
                                !recording.isHeld,
                              ),
                              icon: Icon(
                                recording.isHeld
                                    ? Icons.lock_open_outlined
                                    : Icons.lock_outline,
                                size: 16,
                              ),
                              label: Text(
                                recording.isHeld
                                    ? l10n.conversation_recording_releaseAction
                                    : l10n.conversation_recording_holdAction,
                              ),
                            ),
                            TextButton.icon(
                              onPressed: () => library.setRecordingPrivate(
                                widget.conversation.id,
                                !recording.isPrivate,
                              ),
                              icon: Icon(
                                recording.isPrivate
                                    ? Icons.cloud_outlined
                                    : Icons.cloud_off_outlined,
                                size: 16,
                              ),
                              label: Text(
                                recording.isPrivate
                                    ? l10n.conversation_recording_unmarkPrivateAction
                                    : l10n.conversation_recording_markPrivateAction,
                              ),
                            ),
                            // A private recording's destination (Phase
                            // 3): on this phone, or the home rig via
                            // the Drive drop. Shown only while the
                            // private mark is on — it is the mark's
                            // refinement, not a fourth mark.
                            if (recording.isPrivate) ...[
                              TextButton.icon(
                                onPressed: () =>
                                    library.setRecordingPrivateDestination(
                                  widget.conversation.id,
                                  PrivateDestination.onDevice,
                                ),
                                icon: Icon(
                                  recording.privateDestination ==
                                          PrivateDestination.onDevice
                                      ? Icons.smartphone
                                      : Icons.smartphone_outlined,
                                  size: 16,
                                ),
                                label: Text(
                                  l10n.conversation_recording_destinationOnDevice,
                                ),
                              ),
                              TextButton.icon(
                                onPressed: () =>
                                    library.setRecordingPrivateDestination(
                                  widget.conversation.id,
                                  PrivateDestination.home,
                                ),
                                icon: Icon(
                                  recording.privateDestination ==
                                          PrivateDestination.home
                                      ? Icons.home
                                      : Icons.home_outlined,
                                  size: 16,
                                ),
                                label: Text(
                                  l10n.conversation_recording_destinationHome,
                                ),
                              ),
                            ],
                            TextButton.icon(
                              onPressed: () => library.setRecordingKept(
                                widget.conversation.id,
                                !recording.isKept,
                              ),
                              icon: Icon(
                                recording.isKept
                                    ? Icons.bookmark
                                    : Icons.bookmark_outline,
                                size: 16,
                              ),
                              label: Text(
                                recording.isKept
                                    ? l10n.conversation_recording_unmarkKeptAction
                                    : l10n.conversation_recording_markKeptAction,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  );
                },
              ),

              // Summary
              if (widget.conversation.summary.isNotEmpty) ...[
                Text(
                  l10n.conversationDetail_summaryHeader,
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.deepPurple.withOpacity(0.15),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.deepPurple.withOpacity(0.3)),
                  ),
                  child: Text(widget.conversation.summary),
                ),
                const SizedBox(height: 24),
              ],

              // Transcript
              Row(
                children: [
                  Text(
                    l10n.conversationDetail_transcriptHeader,
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const Spacer(),
                  Text(
                    l10n.conversationDetail_selectTextHint,
                    style: TextStyle(fontSize: 12, color: Colors.grey.shade500),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              ...widget.conversation.segments.map((segment) => _TranscriptRow(segment: segment)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _recordingFact(IconData icon, String label, {bool alert = false}) {
    final color = alert ? Colors.red.shade300 : Colors.grey.shade400;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 14, color: color),
        const SizedBox(width: 4),
        Text(label, style: TextStyle(color: color, fontSize: 13)),
      ],
    );
  }

  void _addAsMemory(BuildContext context) {
    if (_selectedText.isEmpty) return;

    final l10n = L10n.of(context);
    final provider = Provider.of<LibraryController>(context, listen: false);
    provider.addMemory(_selectedText, sourceConversationId: widget.conversation.id);

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(l10n.conversationDetail_memoryAddedSnackbar(
            _selectedText.length > 50 ? '${_selectedText.substring(0, 50)}...' : _selectedText)),
        action: SnackBarAction(
          label: l10n.conversationDetail_viewSnackbarAction,
          onPressed: () => Navigator.pop(context), // Go back to see memories tab
        ),
      ),
    );

    setState(() => _selectedText = '');
  }

  /// Formats a conversation's timestamp in the reader's language.
  ///
  /// `intl` rather than a hand-written month table: the month name and the
  /// order of the parts differ between English and Korean, and the date
  /// symbols for the app's locales are loaded by `GlobalMaterialLocalizations`.
  ///
  /// `DateFormat.Hm` is the 24-hour clock in every locale, which is what this
  /// screen showed before. The task list uses `DateFormat.jm` and so shows a
  /// 12-hour clock in English; unifying the two is a UI decision, not a
  /// localisation one, and is left alone here.
  String _formatFullDate(AppLocalizations l10n, DateTime date) {
    final locale = l10n.localeName;
    return l10n.conversationDetail_dateTimeFormat(
      DateFormat.yMMMd(locale).format(date),
      DateFormat.Hm(locale).format(date),
    );
  }
}

class _TranscriptRow extends StatelessWidget {
  final TranscriptSegment segment;

  const _TranscriptRow({required this.segment});

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              color: _getSpeakerColor(segment.speakerId),
              shape: BoxShape.circle,
            ),
            child: Center(
              child: Text(
                'S${segment.speakerId}',
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 12,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.conversationDetail_speakerLabel(segment.speakerId),
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    color: Colors.grey.shade400,
                    fontSize: 12,
                  ),
                ),
                const SizedBox(height: 4),
                Text(segment.text),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Color _getSpeakerColor(int speakerId) {
    final colors = [
      Colors.blue,
      Colors.green,
      Colors.orange,
      Colors.purple,
      Colors.teal,
    ];
    return colors[speakerId % colors.length];
  }
}
