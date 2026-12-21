import 'package:flutter_test/flutter_test.dart';

import 'package:dosekeeper/main.dart';

import 'prn_widget_harness.dart';

/// The History tab in the real app shell: a correction there must reach Today, whose
/// "last taken" line is what the user goes by before the next as-needed dose.
///
/// Own file: Today does a full refresh here (see the top of prn_widget_harness.dart).
void main() {
  setUpAll(() => prnHarnessSetUpAll('history_tab_test'));
  setUp(prnHarnessSetUp);

  testWidgets('deleting an as-needed dose in History updates Today', (tester) async {
    Future<void> waitFor(Finder finder) async {
      for (var i = 0; i < 400 && finder.evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
      expect(finder, findsOneWidget);
    }

    await tester.runAsync(() async => prnDb.insertPrnLog(
        await addPrnMed(), DateTime.now().subtract(const Duration(hours: 1))));
    await tester.pumpWidget(const DoseKeeperApp());
    await waitFor(find.textContaining('last taken 1h ago'));

    await tester.tap(find.text('History'));
    await waitFor(find.textContaining('taken as needed'));
    await tester.tap(find.byTooltip('Delete this entry'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));

    // Without opening the Today tab, which refreshes it anyway.
    await waitFor(find.text('never taken', skipOffstage: false));
    await waitFor(find.text('No past doses yet'));
  });
}
