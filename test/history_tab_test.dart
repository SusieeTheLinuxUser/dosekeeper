import 'dart:ui' show AppLifecycleState;

import 'package:flutter_test/flutter_test.dart';

import 'package:dosekeeper/main.dart';
import 'package:dosekeeper/models/medication.dart';

import 'prn_widget_harness.dart';

/// The History tab in the real app shell: a correction there must reach Today, whose
/// "last taken" line is what the user goes by before the next as-needed dose, and
/// Today's Undo must reach the history.
///
/// Own file, one test: Today does a full refresh here (see prn_widget_harness.dart).
void main() {
  setUpAll(() => prnHarnessSetUpAll('history_tab_test'));
  setUp(prnHarnessSetUp);

  testWidgets('Today and History follow each other', (tester) async {
    Future<void> waitFor(Finder finder, [Matcher matcher = findsOneWidget]) async {
      for (var i = 0; i < 400 && !matcher.matches(finder, {}); i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
      expect(finder, matcher);
    }

    await tester.runAsync(() async => prnDb.insertPrnLog(
        await addPrnMed(), DateTime.now().subtract(const Duration(hours: 1))));
    await tester.pumpWidget(const DoseKeeperApp());
    await waitFor(find.textContaining('last taken 1h ago'));

    // Logged by mistake, and only noticed on the History tab.
    await tester.tap(find.text('Took one'));
    await waitFor(find.textContaining('2 in last 24h'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('History'));
    await waitFor(find.textContaining('taken as needed'), findsNWidgets(2));
    await tester.tap(find.text('Undo'));
    await waitFor(find.textContaining('taken as needed'));
    await waitFor(find.textContaining('last taken 1h ago', skipOffstage: false));

    await tester.tap(find.byTooltip('Delete this entry'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    // Without opening the Today tab, which refreshes it anyway.
    await waitFor(find.text('never taken', skipOffstage: false));
    await waitFor(find.text('No past doses yet'));

    // An alarm rang while the app was in the background, and only Today's sync stores that.
    await tester.runAsync(() async {
      final at = DateTime.now().subtract(const Duration(hours: 3));
      final med = await prnDb.upsertMedication(const Medication(
          name: 'Alphazine', timesOfDay: [600], daysOfWeek: Medication.everyDay));
      firedEvents.add({
        'doseId': (await prnDb.ensureDose(med, at))!,
        'firedAt': at.millisecondsSinceEpoch,
      });
    });
    tester.binding
      ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
      ..handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await waitFor(find.textContaining(RegExp(r'Missed$')));
  });
}
