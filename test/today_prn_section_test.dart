import 'package:flutter_test/flutter_test.dart';

import 'package:dosekeeper/models/medication.dart';

import 'prn_widget_harness.dart';

/// The Today screen's "As needed" section lists PRN medications (and only those)
/// with a "Took one" button and the usage subtitle; tapping it logs a dose at the
/// exact time and offers an Undo snackbar that removes the row again.
void main() {
  setUpAll(() => prnHarnessSetUpAll('today_prn_section'));
  setUp(prnHarnessSetUp);

  testWidgets('the As needed section lists PRN meds and Took one logs a dose with undo',
      (tester) async {
    final prnId = await prnRun(tester, () => addPrnMed());
    // A scheduled med next to it: it must NOT appear in the As needed section.
    final schedId = await prnRun(
        tester,
        () => prnDb.upsertMedication(const Medication(
              name: 'Sertraline',
              timesOfDay: [540],
              daysOfWeek: Medication.everyDay,
            )));
    await tester.runAsync(() async {
      final now = DateTime.now();
      await prnDb.ensureDose(schedId, DateTime(now.year, now.month, now.day, 9));
    });

    await pumpTodayUntil(tester, find.text('As needed'));
    expect(find.text('Took one'), findsOneWidget,
        reason: 'only the PRN med gets a Took one button');
    expect(find.textContaining('Pain relief'), findsOneWidget);
    expect(find.textContaining('200mg'), findsOneWidget);
    expect(find.text('never taken'), findsOneWidget);

    await tester.tap(find.text('Took one'));
    await pumpTodayUntil(tester, find.textContaining('Logged Pain relief at'));

    // The row is in the database with the exact time, not a slot.
    final logs = await prnRun(tester, () => prnDb.prnLogsForMedication(prnId));
    expect(logs, hasLength(1));
    final now = DateTime.now();
    expect(now.difference(logs.single.takenAt).inSeconds, lessThan(30),
        reason: 'the exact time of the tap must be stored');

    // Wait for the background refresh to render the logged subtitle, so the
    // final "never taken" check below observes a real UI transition rather than
    // matching the initial text. Do not re-pump the widget tree here: that would
    // dismiss the snackbar before Undo can be tapped.
    for (var i = 0;
        i < 400 && find.textContaining('1 in last 24h').evaluate().isEmpty;
        i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(find.textContaining('1 in last 24h'), findsOneWidget,
        reason: 'the usage subtitle must update after logging');

    // The snackbar offers Undo for a few seconds; undo removes the row. Let the
    // snackbar finish its entrance animation before tapping its action.
    expect(find.text('Undo'), findsOneWidget);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('Undo'));
    for (var i = 0; i < 400; i++) {
      final remaining =
          await prnRun(tester, () => prnDb.prnLogsForMedication(prnId));
      if (remaining.isEmpty) break;
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(await prnRun(tester, () => prnDb.prnLogsForMedication(prnId)), isEmpty,
        reason: 'undo must delete the just-logged row');
    // Wait for the undo refresh without re-pumping a new widget tree, then
    // drain the success snackbar's timer so none is pending at test end.
    for (var i = 0; i < 400 && find.text('never taken').evaluate().isEmpty; i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(find.text('never taken'), findsOneWidget);
    // Drain the fake clock past sqflite's 10s lock timer, which a background
    // sync (the refresh _takePrn fires without awaiting) can still hold at
    // test end.
    await tester.pump(const Duration(seconds: 11));
  });
}
