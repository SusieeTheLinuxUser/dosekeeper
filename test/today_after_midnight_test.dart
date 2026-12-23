import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/today_page.dart';

import 'prn_widget_harness.dart';

/// Just after midnight a dose from last evening can still be due. It was nowhere then: Today
/// listed the new day only, and History leaves out what is still due.
/// (Own file: one full-refresh Today test per process.)
void main() {
  setUpAll(() => prnHarnessSetUpAll('after_midnight'));
  setUp(prnHarnessSetUp);

  testWidgets("last evening's dose stays on Today while it is due, apart from tonight's",
      (tester) async {
    tester.view // tall, so every row is on screen
      ..physicalSize = const Size(800, 1600)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    // A Monday. The real clock is far past it, so answers below count as given after midnight.
    var now = DateTime(2026, 11, 9, 23, 50);
    final page = TodayPage(scheduler: _Scheduler(() => now), now: () => now);
    Future<void> waitFor(String text) => pumpTodayUntil(tester, find.text(text), page: page);
    Future<void> clock(int day, int hour, int minute) async {
      now = DateTime(2026, 11, day, hour, minute);
      await tester.pump(const Duration(minutes: 1)); // the page looks at the clock every minute
    }

    Future<Dose> stored(int id) async => (await prnRun<Dose?>(tester, () => prnDb.dose(id)))!;
    Finder inRow(String row, Finder button) =>
        find.descendant(of: find.widgetWithText(Card, row), matching: button);
    double y(String text) => tester.getTopLeft(find.text(text)).dy;

    // Daily medicines, each with its dose of that Monday.
    Future<({int med, int dose})> daily(String name, int hour, int minute) =>
        prnRun(tester, () async {
          final med = await prnDb.upsertMedication(Medication(
            name: name,
            timesOfDay: [hour * 60 + minute],
            daysOfWeek: Medication.everyDay,
          ));
          final dose = await prnDb.ensureDose(med, DateTime(2026, 11, 9, hour, minute));
          return (med: med, dose: dose!);
        });
    final late = await daily('Alphazine', 23, 30);
    final answered = await daily('Betamol', 22, 30);
    final paused = await daily('Gammadine', 23, 0);
    final deleted = await daily('Deltamol', 23, 15);
    final tonight = await prnRun(tester, () async {
      await prnDb.setDoseStatus(answered.dose, DoseStatus.taken,
          at: DateTime(2026, 11, 9, 22, 31));
      await prnDb.setMedicationActive(paused.med, false, DateTime(2026, 11, 9, 23, 5));
      await prnDb.deleteMedication(deleted.med);
      return (await prnDb.ensureDose(late.med, DateTime(2026, 11, 10, 23, 30)))!;
    });

    await waitFor('Monday, 9 November');
    expect(find.text('23:30'), findsOneWidget);
    expect(find.textContaining('Yesterday'), findsNothing);

    // Midnight passes with the page open.
    const stillDue = 'Yesterday 23:30 · still due';
    await clock(10, 0, 10);
    await waitFor(stillDue);
    expect(y('Yesterday, 9 November'), lessThan(y(stillDue)));
    expect(y(stillDue), lessThan(y('Tuesday, 10 November')));
    expect(y('Tuesday, 10 November'), lessThan(y('23:30')), reason: "tonight's own row");
    // The paused medicine's dose was due before the pause. The answered one is done, and the
    // deleted medicine is gone from Today, as before midnight.
    expect(find.text('Yesterday 23:00 · still due'), findsOneWidget);
    expect(find.textContaining('Yesterday '), findsNWidgets(2));

    // Taken: only that dose, and its row stays to show it.
    await tester.tap(inRow(stillDue, find.text('Taken')));
    await waitFor('Yesterday 23:30');
    expect(inRow('Yesterday 23:30', find.byIcon(Icons.check_circle)), findsOneWidget);
    expect(inRow('Yesterday 23:30', find.text('Taken')), findsNothing);
    expect((await stored(late.dose)).status, DoseStatus.taken);
    expect((await stored(tonight)).status, DoseStatus.pending);
    expect(armedIds, contains(tonight));
    expect(armedIds, isNot(contains(late.dose)));
    expect(find.byTooltip('2026-11-09: 2/4 taken'), findsOneWidget);
    expect(find.byTooltip('2026-11-10: 0/2 taken'), findsOneWidget);

    await tester.pump(const Duration(seconds: 1)); // the snackbar slides in
    await tester.tap(find.text('Undo'));
    await waitFor(stillDue);
    expect((await stored(late.dose)).status, DoseStatus.pending);
    expect(armedIds, contains(late.dose));

    // After its 2 h a row goes by itself, just when History starts to list the dose. A finger
    // still on it must not answer the dose that moves into its place.
    await clock(10, 1, 0);
    final press = await tester.startGesture(
        tester.getCenter(inRow('Yesterday 23:00 · still due', find.text('Taken'))));
    await clock(10, 1, 1);
    expect(find.text('Yesterday 23:00 · still due'), findsNothing);
    expect((await stored(paused.dose)).effectiveStatus(now), DoseStatus.missed);
    await press.up();
    await tester.pump();
    expect((await stored(late.dose)).status, DoseStatus.pending);

    // An answered one goes then too.
    await tester.tap(inRow(stillDue, find.byTooltip('Skip')));
    await waitFor('Yesterday 23:30');
    expect((await stored(late.dose)).status, DoseStatus.skipped);
    await clock(10, 1, 31);
    expect(find.textContaining('Yesterday'), findsNothing);
    expect(find.text('23:30'), findsOneWidget);

    // The clock is set back: what is due again shows again, without a new load.
    await clock(10, 0, 50);
    expect(find.text('Yesterday 23:00 · still due'), findsOneWidget);
  });
}

/// Syncs by the test's clock, like the page.
class _Scheduler extends DoseScheduler {
  _Scheduler(this.clock);
  final DateTime Function() clock;

  @override
  Future<void> sync({DateTime? now, DateTime? classifyAt}) =>
      super.sync(now: clock(), classifyAt: classifyAt);
}
