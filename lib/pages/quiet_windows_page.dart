/// The quiet windows settings page (SPEC §6, decision 5): the user
/// defines recurring weekly windows, and audio recorded during an
/// enabled window is held on this phone — unsent, exempt from the
/// retention sweep — until the user releases it by hand.
///
/// The windows live in `SettingsService.quietWindows`; this page is
/// only their editor. Every change writes through immediately, in the
/// settings pages' usual way, and the recording store reads the stored
/// list when the next recording arrives, so an edit here applies to
/// the next recording without anything being rebuilt.
library;

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../core/ids.dart';
import '../core/models/quiet_window.dart';
import '../l10n/l10n.dart';
import '../services/settings_service.dart';

class QuietWindowsPage extends StatefulWidget {
  const QuietWindowsPage({super.key});

  @override
  State<QuietWindowsPage> createState() => _QuietWindowsPageState();
}

class _QuietWindowsPageState extends State<QuietWindowsPage> {
  late List<QuietWindow> _windows = SettingsService.quietWindows;

  /// Replaces the stored list and what the page shows, together: the
  /// two must never disagree, because the store reads the stored copy.
  void _save(List<QuietWindow> windows) {
    SettingsService.quietWindows = windows;
    setState(() => _windows = windows);
  }

  void _addWindow() {
    _save([
      ..._windows,
      QuietWindow(
        id: UuidIdGenerator().newId(),
        // The plain-words default: work hours on weekdays. Whatever
        // the user actually wants is two time pickers away.
        days: const {
          DateTime.monday,
          DateTime.tuesday,
          DateTime.wednesday,
          DateTime.thursday,
          DateTime.friday,
        },
        startMinutes: 9 * 60,
        endMinutes: 17 * 60,
      ),
    ]);
  }

  void _replace(QuietWindow window) {
    _save([
      for (final existing in _windows)
        if (existing.id == window.id) window else existing,
    ]);
  }

  void _delete(QuietWindow window) {
    _save([
      for (final existing in _windows)
        if (existing.id != window.id) existing,
    ]);
  }

  Future<void> _pickTime(QuietWindow window, {required bool start}) async {
    final minutes = start ? window.startMinutes : window.endMinutes;
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(hour: minutes ~/ 60, minute: minutes % 60),
    );
    if (picked == null) return;
    final value = picked.hour * 60 + picked.minute;
    _replace(
      start
          ? window.copyWith(startMinutes: value)
          : window.copyWith(endMinutes: value),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(l10n.quietWindows_title)),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _addWindow,
        icon: const Icon(Icons.add),
        label: Text(l10n.quietWindows_addButton),
      ),
      body: _windows.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Icon(
                      Icons.volume_off_outlined,
                      size: 64,
                      color: Colors.grey,
                    ),
                    const SizedBox(height: 16),
                    Text(
                      l10n.quietWindows_emptyTitle,
                      style: const TextStyle(color: Colors.grey, fontSize: 18),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      l10n.quietWindows_emptySubtitle,
                      style: const TextStyle(color: Colors.grey),
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
              ),
            )
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 96),
              children: [
                for (final window in _windows) ...[
                  _WindowCard(
                    window: window,
                    onChanged: _replace,
                    onDelete: () => _delete(window),
                    onPickStart: () => _pickTime(window, start: true),
                    onPickEnd: () => _pickTime(window, start: false),
                  ),
                  const SizedBox(height: 12),
                ],
              ],
            ),
    );
  }
}

/// One window's editor: the enable switch and delete in the header,
/// the day chips, and the two time pickers.
class _WindowCard extends StatelessWidget {
  const _WindowCard({
    required this.window,
    required this.onChanged,
    required this.onDelete,
    required this.onPickStart,
    required this.onPickEnd,
  });

  final QuietWindow window;
  final ValueChanged<QuietWindow> onChanged;
  final VoidCallback onDelete;
  final VoidCallback onPickStart;
  final VoidCallback onPickEnd;

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    final start = TimeOfDay(
      hour: window.startMinutes ~/ 60,
      minute: window.startMinutes % 60,
    );
    final end = TimeOfDay(
      hour: window.endMinutes ~/ 60,
      minute: window.endMinutes % 60,
    );
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${_daysSummary(l10n)} · ${start.format(context)} – ${end.format(context)}',
                    style: const TextStyle(
                      fontWeight: FontWeight.w600,
                      fontSize: 15,
                    ),
                  ),
                ),
                Switch(
                  value: window.enabled,
                  onChanged: (value) =>
                      onChanged(window.copyWith(enabled: value)),
                  activeThumbColor: const Color(0xFF6C5CE7),
                ),
                IconButton(
                  icon: const Icon(Icons.delete_outline),
                  tooltip: l10n.quietWindows_deleteTooltip,
                  onPressed: onDelete,
                ),
              ],
            ),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                for (
                  var weekday = DateTime.monday;
                  weekday <= DateTime.sunday;
                  weekday++
                )
                  FilterChip(
                    label: Text(
                      // 1 January 2024 was a Monday, so the first week
                      // of 2024 names the weekdays in order.
                      DateFormat.E(
                        l10n.localeName,
                      ).format(DateTime(2024, 1, weekday)),
                    ),
                    selected: window.days.contains(weekday),
                    onSelected: (selected) {
                      final days = {...window.days};
                      if (selected) {
                        days.add(weekday);
                      } else {
                        days.remove(weekday);
                      }
                      onChanged(window.copyWith(days: days));
                    },
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: _timeButton(
                    context,
                    label: l10n.quietWindows_startLabel,
                    time: start,
                    onTap: onPickStart,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _timeButton(
                    context,
                    label: l10n.quietWindows_endLabel,
                    time: end,
                    onTap: onPickEnd,
                  ),
                ),
              ],
            ),
            if (window.endMinutes <= window.startMinutes) ...[
              const SizedBox(height: 8),
              Text(
                l10n.quietWindows_crossesMidnight,
                style: TextStyle(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                  fontSize: 12,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _timeButton(
    BuildContext context, {
    required String label,
    required TimeOfDay time,
    required VoidCallback onTap,
  }) {
    return OutlinedButton(
      onPressed: onTap,
      child: Text('$label: ${time.format(context)}'),
    );
  }

  /// The plain-words day summary for the card header: the three shapes
  /// a user actually means get names, anything else lists its days.
  String _daysSummary(AppLocalizations l10n) {
    final days = window.days;
    if (days.length == 7) return l10n.quietWindows_everyDay;
    if (days.length == 5 &&
        days.containsAll(const {
          DateTime.monday,
          DateTime.tuesday,
          DateTime.wednesday,
          DateTime.thursday,
          DateTime.friday,
        })) {
      return l10n.quietWindows_weekdays;
    }
    if (days.length == 2 &&
        days.containsAll(const {DateTime.saturday, DateTime.sunday})) {
      return l10n.quietWindows_weekends;
    }
    final sorted = days.toList()..sort();
    return [
      for (final weekday in sorted)
        DateFormat.E(l10n.localeName).format(DateTime(2024, 1, weekday)),
    ].join(' · ');
  }
}
