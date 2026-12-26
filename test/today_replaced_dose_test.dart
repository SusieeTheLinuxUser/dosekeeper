import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/today_page.dart';

import 'prn_widget_harness.dart';

void main() {
  setUpAll(() => prnHarnessSetUpAll('today_replaced'));
  setUp(prnHarnessSetUp);

  test('a second tap cannot rewrite the first answer or its time', () async {
    final med = await prnDb.upsertMedication(const Medication(
      name: 'Test',
      timesOfDay: [480],
      daysOfWeek: Medication.everyDay,
    ));
    final dose = (await prnDb.ensureDose(med, DateTime(2026, 11, 10, 8)))!;
    final scheduler = DoseScheduler();
    expect(await scheduler.answerPending(dose, DoseStatus.skipped), isTrue);
    final first = await prnDb.dose(dose);
    expect(await scheduler.answerPending(dose, DoseStatus.taken), isFalse);
    final stored = await prnDb.dose(dose);
    expect(stored!.status, DoseStatus.skipped);
    expect(stored.actionedAt, first!.actionedAt);
  });

  testWidgets('Taken on a replaced dose reports no save and leaves the new alarm alone',
      (tester) async {
    final now = DateTime(2026, 11, 10, 7);
    final page = TodayPage(scheduler: _Scheduler(now), now: () => now);
    Medication daily(int? id, int hour) => Medication(
          id: id,
          name: 'Test',
          timesOfDay: [hour * 60],
          daysOfWeek: Medication.everyDay,
        );
    final med = await prnRun(tester, () => prnDb.upsertMedication(daily(null, 9)));
    await pumpTodayUntil(tester, find.text('09:00'), page: page);

    // The background sync replaces the dose while Today still shows the old button.
    final replacement = await prnRun(tester, () async {
      final old = (await prnDb.dosesBetween(now, DateTime(2026, 11, 11))).single;
      await prnDb.upsertMedication(daily(med, 8));
      await DoseScheduler().sync(now: now);
      expect(await prnDb.dose(old.id!), isNull);
      return (await prnDb.dosesBetween(now, DateTime(2026, 11, 11))).single.id!;
    });
    cancelledIds.clear();
    await tester.tap(find.widgetWithText(FilledButton, 'Taken'));
    await pumpTodayUntil(tester, find.text('08:00'), page: page);
    await tester.pumpAndSettle();

    expect(find.text('Marked as taken.'), findsNothing);
    expect(find.textContaining("Couldn't mark the dose"), findsOneWidget);
    expect(find.text('Undo'), findsNothing);
    expect(cancelledIds, isEmpty);
    expect(armedIds, contains(replacement));
    final dose = await prnRun(tester, () => prnDb.dose(replacement));
    expect(dose!.status, DoseStatus.pending);
  });
}

class _Scheduler extends DoseScheduler {
  _Scheduler(this.clock);
  final DateTime clock;

  @override
  Future<void> sync({DateTime? now, DateTime? classifyAt}) =>
      super.sync(now: clock, classifyAt: classifyAt);
}
