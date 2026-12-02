/// A quiet window: a recurring weekly time span during which recorded
/// audio is held on the phone, unsent, for the user's review (SPEC §6,
/// decision 5).
///
/// The window itself never stops a capture — capture is never locked —
/// it only decides, from a recording's own timestamp, whether the
/// recording is marked held when it enters the store. This file is the
/// pure model and the matching rule; persistence lives in
/// `SettingsService.quietWindows` and the editor in
/// `pages/quiet_windows_page.dart`.
library;

/// One quiet window.
///
/// [days] holds `DateTime.weekday` values (1 = Monday … 7 = Sunday) —
/// the days the window *starts* on. [startMinutes] and [endMinutes] are
/// minutes since midnight, 0–1439.
///
/// An end at or before the start means the window runs past midnight
/// into the next day: 22:00–06:00 starting Monday covers Monday night
/// through Tuesday 06:00, and Tuesday's early hours belong to Monday's
/// window, not Tuesday's. A window whose start equals its end therefore
/// spans a full 24 hours from its start on each selected day.
class QuietWindow {
  const QuietWindow({
    required this.id,
    required this.days,
    required this.startMinutes,
    required this.endMinutes,
    this.enabled = true,
  });

  final String id;

  /// Weekdays the window starts on (`DateTime.weekday`: Mon = 1 …
  /// Sun = 7). An empty set matches nothing.
  final Set<int> days;

  /// Minutes since midnight the window starts, 0–1439.
  final int startMinutes;

  /// Minutes since midnight the window ends, 0–1439. At or before
  /// [startMinutes] the end falls on the following day.
  final int endMinutes;

  /// A disabled window is kept in the list but never holds anything.
  final bool enabled;

  /// How long the window runs, in minutes: 1–1440, wrapping past
  /// midnight when the end is not after the start.
  int get durationMinutes {
    final raw = endMinutes - startMinutes;
    return raw > 0 ? raw : raw + Duration.minutesPerDay;
  }

  /// Whether [time] falls inside this window. Purely temporal: the
  /// [enabled] flag is the caller's concern (see [isQuietTime]).
  bool contains(DateTime time) {
    if (days.isEmpty) return false;
    // A window covering [time] started either today or — for one that
    // crosses midnight — yesterday, and never earlier: the longest a
    // window runs is a full day.
    for (final dayOffset in const [0, -1]) {
      final startDay = DateTime(time.year, time.month, time.day + dayOffset);
      if (!days.contains(startDay.weekday)) continue;
      final start = startDay.add(Duration(minutes: startMinutes));
      final end = start.add(Duration(minutes: durationMinutes));
      if (!time.isBefore(start) && time.isBefore(end)) return true;
    }
    return false;
  }

  QuietWindow copyWith({
    Set<int>? days,
    int? startMinutes,
    int? endMinutes,
    bool? enabled,
  }) {
    return QuietWindow(
      id: id,
      days: days ?? this.days,
      startMinutes: startMinutes ?? this.startMinutes,
      endMinutes: endMinutes ?? this.endMinutes,
      enabled: enabled ?? this.enabled,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'days': days.toList()..sort(),
    'startMinutes': startMinutes,
    'endMinutes': endMinutes,
    'enabled': enabled,
  };

  /// Parses one stored window, or returns null for anything malformed.
  /// Defensive in the same way `SettingsService`'s other JSON readers
  /// are: a value a future build wrote, or a corrupted preference, must
  /// degrade to "no such window", never to a throw at boot.
  static QuietWindow? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final rawDays = json['days'];
    final start = json['startMinutes'];
    final end = json['endMinutes'];
    if (id is! String || id.isEmpty) return null;
    if (rawDays is! List || start is! num || end is! num) return null;
    final days = <int>{};
    for (final raw in rawDays) {
      if (raw is! num) return null;
      final day = raw.toInt();
      if (day < DateTime.monday || day > DateTime.sunday) return null;
      days.add(day);
    }
    final startMinutes = start.toInt();
    final endMinutes = end.toInt();
    if (startMinutes < 0 || startMinutes >= Duration.minutesPerDay) {
      return null;
    }
    if (endMinutes < 0 || endMinutes >= Duration.minutesPerDay) return null;
    return QuietWindow(
      id: id,
      days: days,
      startMinutes: startMinutes,
      endMinutes: endMinutes,
      // Absent means enabled: the flag only exists because the editor
      // writes it, and a window nobody disabled is on.
      enabled: json['enabled'] != false,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is QuietWindow &&
      other.id == id &&
      other.startMinutes == startMinutes &&
      other.endMinutes == endMinutes &&
      other.enabled == enabled &&
      other.days.length == days.length &&
      other.days.containsAll(days);

  @override
  int get hashCode => Object.hash(
    id,
    startMinutes,
    endMinutes,
    enabled,
    Object.hashAllUnordered(days),
  );
}

/// Whether [time] falls inside any enabled window in [windows] — the
/// one question the recording store asks when a recording arrives.
bool isQuietTime(DateTime time, Iterable<QuietWindow> windows) =>
    windows.any((window) => window.enabled && window.contains(time));
