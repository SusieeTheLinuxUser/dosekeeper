import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';

import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/medications_page.dart';

import 'prn_widget_harness.dart';

class _SlowScheduler extends DoseScheduler {
  var syncing = false;
  final done = Completer<void>();

  @override
  Future<bool> syncAfterChange() {
    syncing = true;
    return done.future.then((_) => super.syncAfterChange());
  }
}

/// Pause and resume on the Medications page, against a real database and a faked alarm
/// layer. (These share a file: this page never touches BackupService.)
void main() {
  setUpAll(() => prnHarnessSetUpAll('medications_pause'));
  setUp(prnHarnessSetUp);

  Future<void> turn(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 400 && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(done(), isTrue, reason: 'timed out waiting for the page');
  }

  Future<void> waitFor(WidgetTester tester, Finder finder) async {
    await turn(tester, () => finder.evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    expect(finder, findsOneWidget);
  }

  /// The page with one medication whose alarms are set. Its next dose is in an hour.
  Future<int> pumpPage(WidgetTester tester, {DoseScheduler? scheduler}) async {
    final next = DateTime.now().add(const Duration(hours: 1));
    final id = await prnRun(tester, () async {
      final id = await prnDb.upsertMedication(Medication(
        name: 'Alphazine',
        timesOfDay: [next.hour * 60 + next.minute],
        daysOfWeek: Medication.everyDay,
      ));
      await DoseScheduler().sync();
      return id;
    });
    expect(armedIds, isNotEmpty);
    await tester.pumpWidget(
        MaterialApp(home: MedicationsPage(scheduler: scheduler ?? DoseScheduler())));
    await waitFor(tester, find.text('Alphazine'));
    return id;
  }

  Future<void> pause(WidgetTester tester, {String answer = 'Pause'}) async {
    await tester.tap(find.byTooltip('Pause medication'));
    await tester.pumpAndSettle();
    expect(find.text('Pause Alphazine?'), findsOneWidget);
    await tester.tap(find.text(answer));
    await tester.pumpAndSettle();
  }

  testWidgets('pausing asks, then stops the alarms; resuming sets them again', (tester) async {
    final id = await pumpPage(tester);
    final before = {...armedIds};
    await pause(tester, answer: 'Cancel');
    expect(armedIds, before);
    expect((await prnRun(tester, () => prnDb.medication(id)))!.active, isTrue);

    await pause(tester);
    final today = DateFormat('d MMM yyyy').format(DateTime.now());
    await waitFor(tester, find.textContaining('Paused since $today'));
    expect(armedIds, isEmpty);

    await tester.tap(find.byTooltip('Resume medication'));
    await waitFor(tester, find.textContaining('Alarms for Alphazine are on again.'));
    expect(armedIds, hasLength(before.length));
    expect(find.textContaining('Paused'), findsNothing);
    expect(find.byTooltip('Pause medication'), findsOneWidget);
  });

  testWidgets('it can be resumed once the pause has updated the alarms, not before',
      (tester) async {
    final scheduler = _SlowScheduler();
    await pumpPage(tester, scheduler: scheduler);
    await pause(tester);
    await turn(tester, () => scheduler.syncing);
    // A tap on the Medications tab reloads the list in the meantime.
    unawaited(tester.state<MedicationsPageState>(find.byType(MedicationsPage)).refresh());
    final resume = find.widgetWithIcon(IconButton, Icons.play_arrow);
    await waitFor(tester, resume);
    expect(tester.widget<IconButton>(resume).onPressed, isNull);

    scheduler.done.complete();
    await turn(tester, () => tester.widget<IconButton>(resume).onPressed != null);
    expect(armedIds, isEmpty);
  });

  testWidgets('a pause that could not be saved says so and keeps the alarms', (tester) async {
    await pumpPage(tester);
    final before = {...armedIds};
    await tester.runAsync(() async => (await prnDb.database).execute('''
      CREATE TRIGGER no_writes BEFORE UPDATE ON medications
      BEGIN SELECT RAISE(ABORT, 'simulated disk error'); END
    '''));
    addTearDown(() async =>
        (await prnDb.database).execute('DROP TRIGGER IF EXISTS no_writes'));

    await pause(tester);
    await waitFor(tester, find.text("Couldn't pause Alphazine. Nothing was changed. Try again."));
    expect(armedIds, before);
    expect(find.textContaining('Paused'), findsNothing);
  });

  testWidgets('a pause whose alarm Android keeps says so, and Retry stops it', (tester) async {
    await pumpPage(tester);
    failCancelIds.addAll(armedIds);
    await pause(tester);
    await waitFor(tester, find.text("Change saved, but alarms couldn't be updated."));
    expect(find.textContaining('Paused since'), findsOneWidget);

    failCancelIds.clear();
    await tester.tap(find.text('Retry'));
    await turn(tester, () => armedIds.isEmpty);
  });

  testWidgets('an as-needed medication has no alarms to pause, but can be resumed', (tester) async {
    await prnRun(tester, () async {
      final id = await addPrnMed();
      // Paused first, then made as-needed in the editor.
      await prnDb.setMedicationActive(id, false, DateTime(2026, 11, 9));
      await addPrnMed();
    });
    await tester.pumpWidget(MaterialApp(home: MedicationsPage(scheduler: DoseScheduler())));
    await waitFor(tester, find.textContaining('Paused since 9 Nov 2026'));
    expect(find.byTooltip('Pause medication'), findsNothing);
    await tester.tap(find.byTooltip('Resume medication'));
    await turn(tester, () => find.textContaining('Paused').evaluate().isEmpty);
    expect(find.byTooltip('Resume medication'), findsNothing);
    expect(find.textContaining('on again'), findsNothing, reason: 'it has no alarms');
  });
}
