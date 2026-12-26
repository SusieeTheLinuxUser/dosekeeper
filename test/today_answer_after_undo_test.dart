import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/today_page.dart';

import 'prn_widget_harness.dart';

void main() {
  setUpAll(() => prnHarnessSetUpAll('today_answer_after_undo'));
  setUp(prnHarnessSetUp);

  testWidgets('Undo lets Taken start and the old Skip refresh cannot unlock it', (tester) async {
    final scheduler = _HeldScheduler();
    var undone = false;
    final page = TodayPage(scheduler: scheduler, onUndo: () => undone = true);
    await prnRun(tester, () => prnDb.upsertMedication(const Medication(
          name: 'Test',
          timesOfDay: [720],
          daysOfWeek: Medication.everyDay,
        )));
    final taken = find.widgetWithText(FilledButton, 'Taken');
    await pumpTodayUntil(tester, taken, page: page);
    await tester.tap(find.byTooltip('Skip'));
    await pumpTodayUntil(tester, find.text('Undo'), page: page);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Undo'));
    for (var i = 0; i < 400 && !undone; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(undone, isTrue);
    await tester.pumpAndSettle();
    await tester.tap(taken);
    expect(scheduler.attempts, 1, reason: 'Undo made the dose answerable immediately');

    // End the old Skip refresh while Taken is still saving. Its warning tells
    // us that the old refresh has returned and the pending row is still visible.
    scheduler.finishSkip.complete();
    await pumpTodayUntil(tester, find.textContaining("Couldn't finish the alarm refresh"), page: page);
    await tester.pumpAndSettle();
    await tester.ensureVisible(taken);
    await tester.tap(taken);
    expect(scheduler.attempts, 1, reason: 'only the new Taken can release its own guard');

    scheduler.finishTaken.complete();
    await pumpTodayUntil(tester, find.text('Marked as taken.'), page: page);
    await pumpTodayUntil(tester, find.byIcon(Icons.check_circle), page: page);
    await tester.pumpAndSettle();
    final dose = await prnRun(tester, () => prnDb.dose(scheduler.id));
    expect(dose!.status, DoseStatus.taken);
    expect(find.text('Undo'), findsOneWidget);
  });
}

class _HeldScheduler extends DoseScheduler {
  final finishSkip = Completer<void>();
  final finishTaken = Completer<void>();
  int attempts = 0;
  late int id;
  int refreshes = 0;

  @override
  Future<bool> answerPending(int doseId, DoseStatus status) async {
    if (status == DoseStatus.taken) {
      id = doseId;
      attempts++;
      await finishTaken.future;
    }
    return super.answerPending(doseId, status);
  }

  @override
  Future<void> sync({DateTime? now, DateTime? classifyAt}) async {
    switch (++refreshes) {
      case 2: // Skip
        await finishSkip.future;
        throw StateError('simulated slow failed refresh');
      case 3: // Undo
        await finishTaken.future;
    }
    await super.sync(now: now, classifyAt: classifyAt);
  }
}
