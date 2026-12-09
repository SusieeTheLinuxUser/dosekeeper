import 'package:flutter_test/flutter_test.dart';

import 'prn_widget_harness.dart';

/// A dose logged through the "Safety limit" dialog must be saved with the time
/// "Log anyway" was confirmed, not the time of the first tap (the dialog can
/// stay open for a while; backdating would make the next gap check warn late).
/// (Own file: one full-refresh Today test per process.)
void main() {
  setUpAll(() => prnHarnessSetUpAll('today_prn_confirm_time'));
  setUp(prnHarnessSetUp);

  testWidgets('Log anyway saves the confirm time, not the first tap time',
      (tester) async {
    final prnId = await prnRun(tester, () => addPrnMed(minGapMinutes: 240));
    await prnRun(tester, () => prnDb.insertPrnLog(
        prnId, DateTime.now().subtract(const Duration(hours: 1))));

    await pumpTodayUntil(tester, find.text('Took one'));
    final firstTapAt = DateTime.now();
    await tester.tap(find.text('Took one'));
    await pumpTodayUntil(tester, find.text('Log anyway'));
    // The dialog is now open; separate the confirmation from the first tap by
    // well over one millisecond of real time.
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    final confirmAt = DateTime.now();
    await tester.tap(find.text('Log anyway'));

    for (var i = 0; i < 400; i++) {
      final logs = await prnRun(tester, () => prnDb.prnLogsForMedication(prnId));
      if (logs.length == 2) break;
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    final logs = await prnRun(tester, () => prnDb.prnLogsForMedication(prnId));
    expect(logs, hasLength(2));
    final newLog = logs.first; // newest first
    // Compare at storage precision (whole milliseconds): a log in the same
    // millisecond as confirmAt is still a correct confirm-time log.
    expect(newLog.takenAt.millisecondsSinceEpoch,
        greaterThanOrEqualTo(confirmAt.millisecondsSinceEpoch),
        reason: 'the log must use the confirm time, not the first tap\'s time '
            '(first tap at $firstTapAt, confirm at $confirmAt, log at ${newLog.takenAt})');
    expect(newLog.takenAt.millisecondsSinceEpoch,
        greaterThan(firstTapAt.millisecondsSinceEpoch),
        reason: 'the two taps are separated by real time; a first-tap timestamp '
            'would be strictly earlier');
  });
}
