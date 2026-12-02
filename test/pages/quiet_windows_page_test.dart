import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:libreomi/core/models/quiet_window.dart';
import 'package:libreomi/pages/quiet_windows_page.dart';
import 'package:libreomi/services/secret_store.dart';
import 'package:libreomi/services/settings_service.dart';

import '../support/localized_app.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> initSettings() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await SettingsService.init(secretStore: InMemorySecretStore());
  }

  Future<void> pumpPage(WidgetTester tester) async {
    await tester.pumpWidget(const LocalizedApp(home: QuietWindowsPage()));
    await tester.pumpAndSettle();
  }

  testWidgets('empty state until a window is added', (tester) async {
    await initSettings();
    await pumpPage(tester);

    expect(find.text('No quiet windows'), findsOneWidget);
    expect(find.byType(Card), findsNothing);
  });

  testWidgets('adding a window persists the weekday default', (tester) async {
    await initSettings();
    await pumpPage(tester);

    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();

    expect(SettingsService.quietWindows, hasLength(1));
    final window = SettingsService.quietWindows.single;
    expect(window.days, {1, 2, 3, 4, 5});
    expect(window.startMinutes, 9 * 60);
    expect(window.endMinutes, 17 * 60);
    expect(window.enabled, isTrue);
    expect(find.textContaining('Weekdays'), findsOneWidget);
  });

  testWidgets('day chips, the enable switch and delete write through', (
    tester,
  ) async {
    await initSettings();
    SettingsService.quietWindows = const [
      QuietWindow(
        id: 'w1',
        days: {DateTime.monday},
        startMinutes: 9 * 60,
        endMinutes: 17 * 60,
      ),
    ];
    await pumpPage(tester);

    // Add Saturday to the window's days.
    await tester.tap(find.text('Sat'));
    await tester.pumpAndSettle();
    expect(SettingsService.quietWindows.single.days, {
      DateTime.monday,
      DateTime.saturday,
    });

    // Disable it.
    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();
    expect(SettingsService.quietWindows.single.enabled, isFalse);

    // Delete it: back to the empty state, in the settings and on screen.
    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    expect(SettingsService.quietWindows, isEmpty);
    expect(find.text('No quiet windows'), findsOneWidget);
  });

  testWidgets('a midnight-crossing window says so on its card', (tester) async {
    await initSettings();
    SettingsService.quietWindows = const [
      QuietWindow(
        id: 'night',
        days: {DateTime.monday},
        startMinutes: 22 * 60,
        endMinutes: 6 * 60,
      ),
    ];
    await pumpPage(tester);

    expect(find.text('Runs past midnight into the next day'), findsOneWidget);
  });
}
