import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/ui/today_page.dart';

import 'prn_widget_harness.dart';

/// A pause someone forgot about means no alarms and nothing that says so. Today does.
/// (Own file: one full-refresh Today test per process.)
void main() {
  setUpAll(() => prnHarnessSetUpAll('today_paused'));
  setUp(prnHarnessSetUp);

  testWidgets('Today names a paused medication and keeps a dose that was due before',
      (tester) async {
    final now = DateTime.now();
    final due = DateTime(now.year, now.month, now.day); // midnight: always today, always past
    final id = await prnRun(tester, () async {
      final id = await prnDb.upsertMedication(const Medication(
        name: 'Alphazine',
        dosage: '50mg',
        timesOfDay: [0],
        daysOfWeek: Medication.everyDay,
      ));
      await prnDb.setMedicationActive(id, false, due.add(const Duration(milliseconds: 1)));
      return id;
    });
    final paused = find.textContaining('Resume it on the Medications tab.');
    await pumpTodayUntil(tester, paused);
    expect(find.text('Nothing scheduled today.'), findsOneWidget);
    expect(find.textContaining('Add a medication'), findsNothing);

    await prnRun(tester, () => prnDb.ensureDose(id, due));
    unawaited(tester.state<TodayPageState>(find.byType(TodayPage)).refresh());
    await pumpTodayUntil(tester, find.widgetWithText(FilledButton, 'Taken'));
    expect(find.text('Alphazine  ·  50mg'), findsNWidgets(2)); // the dose and the pause
    expect(paused, findsOneWidget);
    expect(armedIds, isEmpty);
  });
}
