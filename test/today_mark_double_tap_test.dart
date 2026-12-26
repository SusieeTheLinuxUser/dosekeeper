import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/today_page.dart';

import 'prn_widget_harness.dart';

void main() {
  setUpAll(() => prnHarnessSetUpAll('today_mark_double_tap'));
  setUp(prnHarnessSetUp);

  testWidgets('a second Taken before refresh finishes keeps the confirmation and Undo',
      (tester) async {
    final scheduler = _SlowRefresh();
    final page = TodayPage(scheduler: scheduler);
    await prnRun(tester, () => prnDb.upsertMedication(const Medication(
          name: 'Test',
          timesOfDay: [720],
          daysOfWeek: Medication.everyDay,
        )));
    final taken = find.widgetWithText(FilledButton, 'Taken');
    await pumpTodayUntil(tester, taken, page: page);
    scheduler.hold = Completer<void>();
    await tester.tap(taken);
    await pumpTodayUntil(tester, find.text('Marked as taken.'), page: page);
    await tester.pumpAndSettle();

    // The save landed but the same button is still on the old tile.
    await tester.tap(taken);
    scheduler.hold!.complete();
    await pumpTodayUntil(tester, find.byIcon(Icons.check_circle), page: page);
    await tester.pumpAndSettle();
    expect(find.text('Marked as taken.'), findsOneWidget);
    expect(find.text('Undo'), findsOneWidget);
    expect(find.textContaining("Couldn't mark the dose"), findsNothing);
    expect(platformCalls.where((method) => method == 'cancelDose'), hasLength(1));
  });
}

class _SlowRefresh extends DoseScheduler {
  Completer<void>? hold;

  @override
  Future<void> sync({DateTime? now, DateTime? classifyAt}) async {
    await hold?.future;
    await super.sync(now: now, classifyAt: classifyAt);
  }
}
