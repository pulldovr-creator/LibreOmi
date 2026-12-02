import 'package:flutter_test/flutter_test.dart';

import 'package:libreomi/data/egress_repo.dart';
import 'package:libreomi/pages/egress_log_page.dart';

import '../support/localized_app.dart';

void main() {
  testWidgets('an empty log says nothing has left the phone', (tester) async {
    await tester.pumpWidget(
      LocalizedApp(
        home: EgressLogPage(entriesOverride: () async => []),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Nothing has left this phone'), findsOneWidget);
  });

  testWidgets('entries list destination, kind, size and time', (tester) async {
    final entry = EgressEntry(
      id: 'e1',
      occurredAt: DateTime(2026, 9, 6, 14, 30),
      destination: 'gemini-batch',
      kind: 'audio',
      byteCount: 2048,
    );
    await tester.pumpWidget(
      LocalizedApp(
        home: EgressLogPage(entriesOverride: () async => [entry]),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('gemini-batch • audio'), findsOneWidget);
    expect(find.textContaining('2.0 KB'), findsOneWidget);
  });
}
