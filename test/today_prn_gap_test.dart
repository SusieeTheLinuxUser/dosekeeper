import 'package:flutter_test/flutter_test.dart';

import 'prn_widget_harness.dart';

/// The minimum-gap limit on an as-needed medication: tapping "Took one" inside
/// the gap shows a warning dialog; Cancel logs nothing, "Log anyway" logs anyway
/// (a warning, never a block).
void main() {
  setUpAll(() => prnHarnessSetUpAll('today_prn_gap'));
  setUp(prnHarnessSetUp);

  testWidgets('a gap limit shows a warning dialog; Log anyway logs, Cancel does not',
      (tester) async {
    final prnId = await prnRun(tester, () => addPrnMed(minGapMinutes: 240));
    final oneHourAgo = DateTime.now().subtract(const Duration(hours: 1));
    await prnRun(tester, () => prnDb.insertPrnLog(prnId, oneHourAgo));

    await pumpTodayUntil(tester, find.text('Took one'));
    expect(find.textContaining('last taken 1h ago · 1 in last 24h'), findsOneWidget);

    // First tap: the warning appears, Cancel leaves the log count alone.
    await tester.tap(find.text('Took one'));
    await pumpTodayUntil(tester, find.text('Log anyway'));
    expect(
      find.textContaining(
          'Last dose was 1h ago, the minimum gap is 4h. Log anyway?'),
      findsOneWidget,
    );
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(await prnRun(tester, () => prnDb.prnLogsForMedication(prnId)), hasLength(1),
        reason: 'Cancel must not log anything');

    // Second tap: Log anyway logs despite the limit (a warning, never a block).
    await tester.tap(find.text('Took one'));
    await pumpTodayUntil(tester, find.text('Log anyway'));
    await tester.tap(find.text('Log anyway'));
    for (var i = 0; i < 400; i++) {
      final logs = await prnRun(tester, () => prnDb.prnLogsForMedication(prnId));
      if (logs.length == 2) break;
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(await prnRun(tester, () => prnDb.prnLogsForMedication(prnId)), hasLength(2),
        reason: 'Log anyway must log the dose even though the gap was exceeded');
  });
}
