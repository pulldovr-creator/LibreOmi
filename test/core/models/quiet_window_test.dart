import 'package:flutter_test/flutter_test.dart';

import 'package:libreomi/core/models/quiet_window.dart';

void main() {
  // January 2024: the 1st was a Monday, so the 1st–7th run Mon–Sun and
  // the 8th is the next Monday. All times local, like the matcher.
  DateTime at(int day, int hour, [int minute = 0]) =>
      DateTime(2024, 1, day, hour, minute);

  QuietWindow window({
    Set<int> days = const {DateTime.monday},
    int start = 9 * 60,
    int end = 17 * 60,
    bool enabled = true,
  }) => QuietWindow(
    id: 'w1',
    days: days,
    startMinutes: start,
    endMinutes: end,
    enabled: enabled,
  );

  group('same-day window', () {
    final w = window();

    test('matches inside the span, start inclusive and end exclusive', () {
      expect(w.contains(at(1, 9)), isTrue);
      expect(w.contains(at(1, 12, 30)), isTrue);
      expect(w.contains(at(1, 16, 59)), isTrue);
      expect(w.contains(at(1, 17)), isFalse);
    });

    test('does not match outside the span', () {
      expect(w.contains(at(1, 8, 59)), isFalse);
      expect(w.contains(at(1, 20)), isFalse);
    });

    test('does not match on a day that is not selected', () {
      expect(w.contains(at(2, 12)), isFalse); // Tuesday
      expect(w.contains(at(7, 12)), isFalse); // Sunday
    });

    test('matches on every selected day', () {
      final weekdays = window(days: const {1, 2, 3, 4, 5});
      expect(weekdays.contains(at(3, 12)), isTrue); // Wednesday
      expect(weekdays.contains(at(5, 12)), isTrue); // Friday
      expect(weekdays.contains(at(6, 12)), isFalse); // Saturday
    });

    test('an empty day set matches nothing', () {
      expect(window(days: const {}).contains(at(1, 12)), isFalse);
    });
  });

  group('midnight-crossing window', () {
    // Monday 22:00 – 06:00.
    final w = window(start: 22 * 60, end: 6 * 60);

    test('matches late on the starting day', () {
      expect(w.contains(at(1, 22)), isTrue);
      expect(w.contains(at(1, 23, 59)), isTrue);
      expect(w.contains(at(1, 21, 59)), isFalse);
    });

    test('matches in the small hours of the following day', () {
      expect(w.contains(at(2, 0)), isTrue);
      expect(w.contains(at(2, 5, 59)), isTrue);
      expect(w.contains(at(2, 6)), isFalse);
    });

    test('the following day is not itself a starting day', () {
      // Tuesday 23:00 would need Tuesday selected; only Monday is.
      expect(w.contains(at(2, 23)), isFalse);
      // And Wednesday's small hours belong to a Tuesday window that
      // does not exist.
      expect(w.contains(at(3, 3)), isFalse);
    });

    test('a Sunday window covers Monday morning, not Monday night', () {
      final sunday = window(
        days: const {DateTime.sunday},
        start: 22 * 60,
        end: 6 * 60,
      );
      expect(sunday.contains(at(8, 3)), isTrue); // Monday 03:00
      expect(sunday.contains(at(8, 23)), isFalse); // Monday 23:00
    });
  });

  group('isQuietTime', () {
    test('a disabled window holds nothing', () {
      final w = window(enabled: false);
      expect(w.contains(at(1, 12)), isTrue); // temporal match stands
      expect(isQuietTime(at(1, 12), [w]), isFalse);
    });

    test('any enabled matching window is enough', () {
      final miss = window(days: const {DateTime.tuesday});
      final hit = window();
      expect(isQuietTime(at(1, 12), [miss, hit]), isTrue);
      expect(isQuietTime(at(1, 12), [miss]), isFalse);
      expect(isQuietTime(at(1, 12), const []), isFalse);
    });
  });

  group('json', () {
    test('round-trips through toJson/fromJson', () {
      final w = window(
        days: const {5, 1, 3},
        start: 22 * 60,
        end: 6 * 60,
        enabled: false,
      );
      expect(QuietWindow.fromJson(w.toJson()), w);
    });

    test('an absent enabled flag reads as enabled', () {
      final json = window().toJson()..remove('enabled');
      expect(QuietWindow.fromJson(json)!.enabled, isTrue);
    });

    test('malformed values parse to null, never throw', () {
      expect(QuietWindow.fromJson(null), isNull);
      expect(QuietWindow.fromJson('nope'), isNull);
      expect(QuietWindow.fromJson(const {}), isNull);
      expect(
        QuietWindow.fromJson(const {
          'id': 'w',
          'days': [1, 9], // no ninth weekday
          'startMinutes': 0,
          'endMinutes': 60,
        }),
        isNull,
      );
      expect(
        QuietWindow.fromJson(const {
          'id': 'w',
          'days': [1],
          'startMinutes': 0,
          'endMinutes': 1440, // a day has no 1440th minute
        }),
        isNull,
      );
    });
  });
}
