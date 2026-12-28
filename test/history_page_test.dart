import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';

import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/history_page.dart';

import 'prn_widget_harness.dart';

/// A sync that takes a while, and then could not update the alarms.
class _SlowScheduler extends DoseScheduler {
  final done = Completer<void>();

  @override
  Future<bool> syncAfterChange() => done.future.then((_) => false);
}

/// The History page against a real database (via FFI) and a faked alarm layer: what it
/// lists, and that a correction reaches the stored dose, its alarm and Today.
///
/// These tests can share a file: this page never touches BackupService (see the comment
/// at the top of prn_widget_harness.dart).
void main() {
  setUpAll(() => prnHarnessSetUpAll('history_page_test'));
  setUp(prnHarnessSetUp);

  // The page reads the real clock, so every time here is relative to it.
  final now = DateTime.now();
  DateTime daysAgo(int days, int hour, [int minute = 0]) =>
      DateTime(now.year, now.month, now.day - days, hour, minute);

  /// Next due in three days: a sync then never adds a past dose of its own to the list,
  /// whatever time of day the test runs.
  Future<int> addMed(String name, {String dosage = ''}) =>
      prnDb.upsertMedication(Medication(
        name: name,
        dosage: dosage,
        timesOfDay: const [540],
        daysOfWeek: {daysAgo(-3, 9).weekday},
      ));

  /// A dose with an answer ([status]) given at [marked], or unanswered.
  Future<int> addDose(int medId, DateTime at, [DoseStatus? status, DateTime? marked]) async {
    final id = (await prnDb.ensureDose(medId, at))!;
    if (status != null) await prnDb.setDoseStatus(id, status, at: marked ?? at);
    return id;
  }

  Future<void> turn(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 400 && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(done(), isTrue, reason: 'timed out waiting for the page');
  }

  Future<void> waitFor(WidgetTester tester, Finder finder) =>
      turn(tester, () => finder.evaluate().isNotEmpty);

  /// Pumps the page on a tall screen, so every entry is built. Returns how often it
  /// told Today to refresh.
  Future<int Function()> pumpHistory(WidgetTester tester, Finder until,
      {DoseScheduler? scheduler}) async {
    tester.view
      ..physicalSize = const Size(800, 3000)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var changes = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: HistoryPage(scheduler: scheduler ?? DoseScheduler(), onChanged: () => changes++),
      ),
    ));
    await waitFor(tester, until);
    return () => changes;
  }

  Future<void> choose(WidgetTester tester, String choice) async {
    // Off while the previous change is still updating the alarms.
    final button = find.byType(PopupMenuButton<void>);
    await turn(tester, () => tester.widget<PopupMenuButton<void>>(button).enabled);
    await tester.tap(find.byTooltip('Change this entry'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(choice));
    await tester.pumpAndSettle();
  }

  testWidgets('lists past doses by day, newest first, and nothing still due', (tester) async {
    await tester.runAsync(() async {
      final med = await addMed('Sertraline', dosage: '50mg');
      final gone = await addMed('Old med');
      final prn = await addPrnMed();
      await addDose(med, daysAgo(4, 9), DoseStatus.taken, daysAgo(4, 9, 7));
      await addDose(med, daysAgo(3, 9), DoseStatus.skipped, daysAgo(2, 18, 20));
      await addDose(med, daysAgo(2, 9)); // never answered
      await addDose(med, now.subtract(const Duration(minutes: 30))); // in its 2 h grace
      await addDose(med, now.add(const Duration(hours: 1)));
      await addDose(gone, daysAgo(4, 8), DoseStatus.taken);
      await prnDb.deleteMedication(gone);
      await prnDb.insertPrnLog(prn, daysAgo(2, 15, 30));
    });
    await pumpHistory(tester, find.textContaining('Sertraline'));

    String day(int ago) => DateFormat('EEEE, d MMMM yyyy').format(daysAgo(ago, 9));
    final inOrder = [
      find.text(day(2)),
      find.text('15:30 · taken as needed'),
      find.text('09:00 · Missed (alarm may not have rung)'),
      find.text(day(3)),
      find.text('09:00 · Skipped, marked ${DateFormat('d MMM').format(daysAgo(2, 9))} 18:20'),
      find.text(day(4)),
      find.text('09:00 · Taken, marked 09:07'),
      find.text('Old med (deleted)'),
    ];
    final tops = [for (final f in inOrder) tester.getTopLeft(f).dy];
    expect(tops, [...tops]..sort(), reason: 'newest day first, newest dose first in a day');
    // Three Sertraline entries: the due and the upcoming dose belong to Today.
    expect(find.text('Sertraline  ·  50mg'), findsNWidgets(3));
  });

  testWidgets('the filter shows one medication', (tester) async {
    await tester.runAsync(() async {
      await addDose(await addMed('Alpha'), daysAgo(2, 9), DoseStatus.taken);
      await addDose(await addMed('Beta'), daysAgo(1, 9), DoseStatus.taken);
      await addMed('No history'); // would filter to an empty page: not offered
    });
    await pumpHistory(tester, find.text('Alpha'));
    await tester.tap(find.text('All medications'));
    await tester.pumpAndSettle();
    expect(find.text('No history'), findsNothing);
    await tester.tap(find.text('Beta').last);
    await tester.pumpAndSettle();

    expect(find.widgetWithText(ListTile, 'Beta'), findsOneWidget);
    expect(find.widgetWithText(ListTile, 'Alpha'), findsNothing);
  });

  testWidgets('a missed dose corrected to taken is stored and its snooze cancelled',
      (tester) async {
    late int id;
    await tester.runAsync(() async => id = await addDose(await addMed('Alpha'), daysAgo(1, 9)));
    final changes = await pumpHistory(tester, find.textContaining('Missed'));
    armedIds.add(id); // a snooze can outlive the 2 h after which the dose reads as missed
    platformCalls.clear();

    await choose(tester, 'Change to taken');
    await turn(tester, () => changes() == 1);
    expect(platformCalls.take(2), ['cancelDose', 'updateWidget'],
        reason: 'the widget is told before the sync: the app can be gone before that ends');

    final stored = await prnRun(tester, () => prnDb.dose(id));
    expect(stored!.status, DoseStatus.taken);
    expect(armedIds, isNot(contains(id)), reason: 'an answered dose must not ring');
    // Marked now, not claimed to be taken at 09:00 yesterday.
    expect(find.textContaining('09:00 · Taken, marked ${DateFormat('d MMM').format(now)}'),
        findsOneWidget);

    // And back: a wrong correction can be corrected too.
    await choose(tester, 'Change to missed');
    await waitFor(tester, find.textContaining('· Missed'));
    final again = await prnRun(tester, () => prnDb.dose(id));
    expect((again!.status, again.actionedAt), (DoseStatus.pending, null));
    expect(armedIds, isNot(contains(id)), reason: 'missed long ago: nothing left to ring');
  });

  testWidgets('a wrong Taken on a dose still due gets its alarm back', (tester) async {
    late int id;
    await tester.runAsync(() async {
      final at = DateTime(now.year, now.month, now.day, now.hour, now.minute)
          .add(const Duration(minutes: 45));
      final med = await prnDb.upsertMedication(Medication(
          name: 'Alpha',
          timesOfDay: [at.hour * 60 + at.minute],
          daysOfWeek: Medication.everyDay));
      id = await addDose(med, at, DoseStatus.taken, now);
    });
    await pumpHistory(tester, find.textContaining('· Taken'));

    await choose(tester, 'Not taken yet');
    await waitFor(tester, find.text('Not taken yet. Its alarm is on again.'));

    expect(armedIds, contains(id));
    expect((await prnRun(tester, () => prnDb.dose(id)))!.status, DoseStatus.pending);
    expect(find.text('Alpha'), findsNothing, reason: 'due again: back on Today, not history');
  });

  testWidgets('a dose its schedule no longer has is not offered an alarm', (tester) async {
    await tester.runAsync(() async => addDose(
        await addMed('Alpha'), now.subtract(const Duration(minutes: 30)), DoseStatus.taken));
    await pumpHistory(tester, find.textContaining('· Taken'));

    await tester.tap(find.byTooltip('Change this entry'));
    await tester.pumpAndSettle();
    expect(find.text('Change to skipped'), findsOneWidget);
    expect(find.text('Not taken yet'), findsNothing);
  });

  testWidgets('a dose from the current pause is not offered "missed", which would delete it',
      (tester) async {
    await tester.runAsync(() async {
      for (final (name, hour) in [('Paused', 21), ('Resumed', 20), ('Deleted', 19)]) {
        final med = await addMed(name);
        // Taken a little early, and paused before it was due.
        await addDose(med, daysAgo(2, hour), DoseStatus.taken, daysAgo(2, hour - 1, 45));
        await prnDb.setMedicationActive(med, false, daysAgo(2, hour - 1, 50));
        if (name == 'Resumed') await prnDb.setMedicationActive(med, true, daysAgo(2, hour - 1, 55));
        if (name == 'Deleted') await prnDb.deleteMedication(med); // keeps its whole history
      }
    });
    await pumpHistory(tester, find.text('Paused'));
    for (final (i, missed) in [findsNothing, findsOneWidget, findsOneWidget].indexed) {
      await tester.tap(find.byTooltip('Change this entry').at(i));
      await tester.pumpAndSettle();
      expect(find.text('Change to skipped'), findsOneWidget);
      expect(find.text('Change to missed'), missed);
      await tester.tapAt(Offset.zero); // closes the menu
      await tester.pumpAndSettle();
    }
  });

  testWidgets('a pick stays with its dose when the list moves under the open menu',
      (tester) async {
    late int mine, newer;
    await tester.runAsync(() async => mine = await addDose(await addMed('Alpha'), daysAgo(1, 9)));
    await pumpHistory(tester, find.textContaining('Missed'));
    await tester.tap(find.byTooltip('Change this entry'));
    await tester.pumpAndSettle();

    // Another alarm is answered meanwhile, and its dose takes this one's place.
    await tester.runAsync(() async {
      newer = await addDose(await addMed('Beta'), daysAgo(1, 10), DoseStatus.taken);
      await tester.state<HistoryPageState>(find.byType(HistoryPage)).refresh();
    });
    await tester.pump();
    expect(find.text('Beta'), findsOneWidget);

    await tester.tap(find.text('Change to skipped'));
    await waitFor(tester, find.textContaining('· Skipped'));
    expect((await prnRun(tester, () => prnDb.dose(mine)))!.status, DoseStatus.skipped);
    expect((await prnRun(tester, () => prnDb.dose(newer)))!.status, DoseStatus.taken);
  });

  testWidgets('an answer from the alarm screen is stored before the list loads',
      (tester) async {
    await tester.runAsync(() async {
      final id = await addDose(await addMed('Alpha'), daysAgo(1, 9));
      pendingActions.add({
        'doseId': id,
        'action': 'TAKEN',
        'at': daysAgo(1, 9, 5).millisecondsSinceEpoch,
      });
    });
    await pumpHistory(tester, find.text('09:00 · Taken, marked 09:05'));
  });

  testWidgets('an answer that could not be stored is not passed off as missed', (tester) async {
    await tester.runAsync(() async {
      final id = await addDose(await addMed('Alpha'), daysAgo(1, 9));
      pendingActions.add({
        'doseId': id,
        'action': 'TAKEN',
        'at': daysAgo(1, 9, 5).millisecondsSinceEpoch,
      });
      await (await prnDb.database).execute('''
        CREATE TRIGGER no_writes BEFORE UPDATE ON doses
        BEGIN SELECT RAISE(ABORT, 'simulated disk error'); END
      ''');
    });
    addTearDown(() async =>
        (await prnDb.database).execute('DROP TRIGGER IF EXISTS no_writes'));
    await pumpHistory(tester, find.textContaining('· Missed'));
    final warning = find.textContaining("An answer from the alarm screen couldn't be saved yet");
    expect(warning, findsOneWidget);

    await tester.runAsync(
        () async => (await prnDb.database).execute('DROP TRIGGER no_writes'));
    await tester.fling(find.text('Alpha'), const Offset(0, 1500), 1000); // pull to refresh
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(seconds: 1)); // let go: it settles, then refreshes
    }
    await waitFor(tester, find.text('09:00 · Taken, marked 09:05'));
    expect(warning, findsNothing);
    await tester.pumpAndSettle();
  });

  testWidgets('deleting an as-needed dose corrects the limits, after asking', (tester) async {
    late int med;
    await tester.runAsync(() async {
      med = await addPrnMed(minGapMinutes: 240, maxPer24h: 2);
      await prnDb.insertPrnLog(med, now.subtract(const Duration(hours: 6)));
      await prnDb.insertPrnLog(med, now.subtract(const Duration(hours: 1)));
    });
    // What Today checks before the next "Took one".
    Future<String?> warning() async => PrnLimits.warningFor(
          (await prnDb.medication(med))!,
          [for (final l in await prnDb.prnLogsForMedication(med)) l.takenAt],
          now,
        );
    expect(await prnRun(tester, warning),
        allOf(contains('minimum gap'), contains('2 in the last 24h')));

    final changes = await pumpHistory(tester, find.textContaining('as needed'));
    // Newest first, so this is the dose from an hour ago.
    await tester.tap(find.byTooltip('Delete this entry').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(await prnRun(tester, () => prnDb.prnLogsForMedication(med)), hasLength(2));

    await tester.tap(find.byTooltip('Delete this entry').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await turn(tester, () => changes() == 1);

    expect(find.textContaining('as needed'), findsOneWidget);
    expect(await prnRun(tester, warning), isNull,
        reason: 'one dose 6 h ago is inside neither limit');
  });

  testWidgets('a change that could not be saved says so, and Retry saves it', (tester) async {
    late int id;
    await tester.runAsync(() async {
      id = await addDose(await addMed('Alpha'), daysAgo(1, 9), DoseStatus.skipped);
      await (await prnDb.database).execute('''
        CREATE TRIGGER no_writes BEFORE UPDATE ON doses
        BEGIN SELECT RAISE(ABORT, 'simulated disk error'); END
      ''');
    });
    addTearDown(() async =>
        (await prnDb.database).execute('DROP TRIGGER IF EXISTS no_writes'));
    final changes = await pumpHistory(tester, find.textContaining('Skipped'));

    await choose(tester, 'Change to taken');
    await waitFor(tester, find.text("Couldn't save the change."));
    expect(find.textContaining('Skipped'), findsOneWidget);
    expect(cancelledIds, isEmpty);

    await tester.runAsync(
        () async => (await prnDb.database).execute('DROP TRIGGER no_writes'));
    await tester.pumpAndSettle(); // the snackbar finishes sliding in
    await tester.tap(find.text('Retry'));
    await turn(tester, () => changes() == 1);
    expect((await prnRun(tester, () => prnDb.dose(id)))!.status, DoseStatus.taken);
  });

  testWidgets('Retry after a failed save does not overwrite a newer answer', (tester) async {
    late int id;
    await tester.runAsync(() async {
      id = await addDose(await addMed('Alpha'), daysAgo(1, 9));
      await (await prnDb.database).execute('''
        CREATE TRIGGER no_writes BEFORE UPDATE ON doses
        BEGIN SELECT RAISE(ABORT, 'simulated disk error'); END
      ''');
    });
    addTearDown(() async =>
        (await prnDb.database).execute('DROP TRIGGER IF EXISTS no_writes'));
    await pumpHistory(tester, find.textContaining('Missed'));

    await choose(tester, 'Change to skipped');
    await waitFor(tester, find.text("Couldn't save the change."));

    await tester.runAsync(() async {
      await (await prnDb.database).execute('DROP TRIGGER no_writes');
      // A later answer, as if the alarm screen stored Taken after the failed tap.
      await prnDb.setDoseStatus(id, DoseStatus.taken,
          at: DateTime.now().add(const Duration(seconds: 2)));
    });
    expect((await prnRun(tester, () => prnDb.dose(id)))!.status, DoseStatus.taken);
    await tester.pumpAndSettle(); // the snackbar finishes sliding in
    expect(find.text('Retry'), findsOneWidget);
    await tester.tap(find.text('Retry'));
    await turn(tester, () => find.textContaining('· Taken').evaluate().isNotEmpty);
    expect((await prnRun(tester, () => prnDb.dose(id)))!.status, DoseStatus.taken,
        reason: 'Retry must not put the failed Skip over the newer Taken');
  });

  testWidgets('a correction still saves after the phone clock moves backward', (tester) async {
    late int id;
    final ahead = DateTime.now().add(const Duration(minutes: 4));
    await tester.runAsync(() async {
      id = await addDose(await addMed('Alpha'), daysAgo(1, 9), DoseStatus.skipped, ahead);
    });
    await pumpHistory(tester, find.textContaining('Skipped'));

    await choose(tester, 'Change to taken');
    await turn(tester, () => find.textContaining('· Taken').evaluate().isNotEmpty);
    expect((await prnRun(tester, () => prnDb.dose(id)))!.status, DoseStatus.taken);
    // A late native Skip with the old time must not win: the correction is stored later.
    await prnRun(
      tester,
      () => prnDb.setDoseStatus(id, DoseStatus.skipped, at: ahead),
    );
    expect((await prnRun(tester, () => prnDb.dose(id)))!.status, DoseStatus.taken);
  });

  testWidgets('a saved change whose alarm could not be cancelled says so', (tester) async {
    late int id;
    await tester.runAsync(() async => id = await addDose(await addMed('Alpha'), daysAgo(1, 9)));
    failCancelIds.add(id);
    await pumpHistory(tester, find.textContaining('Missed'));

    await choose(tester, 'Change to skipped');
    await waitFor(tester, find.text("Change saved, but alarms couldn't be updated."));
    expect(find.textContaining('Skipped'), findsOneWidget);

    // Taken on the alarm screen meanwhile: Retry is about the alarm, it must not skip it again.
    failCancelIds.clear();
    await prnRun(tester, () => prnDb.setDoseStatus(id, DoseStatus.taken));
    await tester.pumpAndSettle(); // the snackbar finishes sliding in
    await tester.tap(find.text('Retry'));
    await waitFor(tester, find.textContaining('· Taken'));
    expect(cancelledIds, contains(id));

    // Unanswered again meanwhile, so its alarm is on again: Retry must not cancel it.
    failCancelIds.add(id);
    await choose(tester, 'Change to skipped');
    await waitFor(tester, find.text('Retry'));
    failCancelIds.clear();
    cancelledIds.clear();
    await prnRun(tester, () => prnDb.revertDoseToPending(id, from: DoseStatus.skipped));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Retry'));
    await waitFor(tester, find.textContaining('· Missed'));
    expect(cancelledIds, isEmpty);

    // The next change takes an older Retry away.
    failCancelIds.add(id);
    await choose(tester, 'Change to skipped');
    await waitFor(tester, find.text('Retry'));
    failCancelIds.clear();
    await choose(tester, 'Change to taken');
    await waitFor(tester, find.textContaining('· Taken'));
    expect(find.text('Retry'), findsNothing);
  });

  testWidgets('the next change waits until the first one has updated the alarms', (tester) async {
    await tester.runAsync(() async => addDose(await addMed('Alpha'), daysAgo(1, 9)));
    final slow = _SlowScheduler();
    await pumpHistory(tester, find.textContaining('Missed'), scheduler: slow);

    await choose(tester, 'Change to skipped');
    await waitFor(tester, find.textContaining('· Skipped'));
    // Changed now, the first one would still offer a Retry that puts Skipped back.
    await tester.tap(find.byTooltip('Change this entry'));
    await tester.pumpAndSettle();
    expect(find.text('Change to taken'), findsNothing);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'Export')).onPressed, isNull,
        reason: 'the list may not show the change yet');

    slow.done.complete();
    await waitFor(tester, find.text('Retry'));
    await choose(tester, 'Change to taken');
    await waitFor(tester, find.textContaining('· Taken'));
  });

  testWidgets('a history that could not be read never looks empty', (tester) async {
    await tester.runAsync(() async {
      await addDose(await addMed('Alpha'), daysAgo(1, 9), DoseStatus.taken);
      await (await prnDb.database).execute('ALTER TABLE doses RENAME TO doses_away');
    });
    await pumpHistory(tester, find.textContaining("Couldn't load your history."));
    expect(find.text('Export'), findsNothing);
    await tester.runAsync(() async =>
        (await prnDb.database).execute('ALTER TABLE doses_away RENAME TO doses'));
    await tester.tap(find.text('Retry'));
    await waitFor(tester, find.text('Alpha'));
  });

  testWidgets('one damaged as-needed row does not hide the scheduled doses', (tester) async {
    await tester.runAsync(() async {
      await addDose(await addMed('Alpha'), daysAgo(1, 9), DoseStatus.taken);
      await (await prnDb.database).insert(
          'prn_logs', {'medication_id': await addPrnMed(), 'taken_at': 'corrupt'});
    });
    await pumpHistory(tester, find.text('Alpha'));
    expect(find.textContaining('As-needed doses are left out below.'), findsOneWidget);

    // The file lacks them as well: said again before saving it.
    await tester.tap(find.text('Export'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Some doses may be missing'), findsOneWidget);
  });

  group('export', () {
    final files = <Map<Object?, Object?>>[];
    setUp(() {
      files.clear();
      onSaveCsv = (file) async {
        files.add(file);
        return true;
      };
    });

    String text() => utf8.decode(files.single['bytes'] as Uint8List);

    Future<void> tap(WidgetTester tester, String label) async {
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }

    testWidgets('one line for every dose listed, with the same words', (tester) async {
      await tester.runAsync(() async {
        final med = await addMed('Żółć; "forte"', dosage: '1/2');
        final gone = await addMed('+D3');
        await addDose(med, daysAgo(4, 9), DoseStatus.taken, daysAgo(4, 9, 7));
        await addDose(med, daysAgo(3, 9), DoseStatus.skipped, daysAgo(2, 18, 20));
        await addDose(med, daysAgo(2, 9)); // never answered
        await addDose(med, now.subtract(const Duration(minutes: 30))); // still due: not listed
        await addDose(gone, daysAgo(4, 8), DoseStatus.taken);
        await prnDb.deleteMedication(gone);
        await prnDb.insertPrnLog(await addPrnMed(), daysAgo(2, 15, 30));
      });
      await pumpHistory(tester, find.text('Export'));
      await tap(tester, 'Export');
      expect(find.textContaining('(all medications)'), findsOneWidget);
      await tap(tester, 'Save as…');

      String day(int ago) => DateFormat('yyyy-MM-dd').format(daysAgo(ago, 9));
      expect(files.single['name'], 'dosekeeper-history-${day(0)}.csv');
      expect(text().split('\r\n'), [
        'Date;Time;Medication;Current dosage;Type;Status;Marked at',
        '${day(2)};15:30;Pain relief;200mg;As needed;Taken;',
        '${day(2)};09:00;"Żółć; ""forte""";\'1/2;Scheduled;Missed;',
        '${day(3)};09:00;"Żółć; ""forte""";\'1/2;Scheduled;Skipped;${day(2)} 18:20',
        '${day(4)};09:00;"Żółć; ""forte""";\'1/2;Scheduled;Taken;${day(4)} 09:07',
        "${day(4)};08:00;'+D3 (deleted);;Scheduled;Taken;${day(4)} 08:00",
        '',
      ]);
      expect(find.text('File saved.'), findsOneWidget);
    });

    testWidgets('a filtered list exports only that medication, and says so', (tester) async {
      late final int beta;
      await tester.runAsync(() async {
        await addDose(await addMed('Alpha'), daysAgo(2, 9), DoseStatus.taken);
        await addDose(beta = await addMed('Beta', dosage: '5 mg'), daysAgo(1, 9));
      });
      await pumpHistory(tester, find.text('Alpha'));
      await tap(tester, 'All medications');
      await tester.tap(find.textContaining('Beta').last);
      await tester.pumpAndSettle();
      await tap(tester, 'Export');
      expect(find.textContaining('(only Beta  ·  5 mg)'), findsOneWidget);

      // An alarm rings and is answered while the question is open.
      await tester.runAsync(() async {
        await addDose(beta, daysAgo(1, 10), DoseStatus.skipped);
        await tester.state<HistoryPageState>(find.byType(HistoryPage)).refresh();
      });
      await tap(tester, 'Save as…');

      expect(text(), allOf(contains('Missed'), contains('Skipped'), isNot(contains('Alpha'))));
    });

    testWidgets('says what the file is first, and Cancel saves nothing', (tester) async {
      await tester.runAsync(() async => addDose(await addMed('Alpha'), daysAgo(1, 9)));
      await pumpHistory(tester, find.text('Export'));
      await tap(tester, 'Export');
      expect(find.textContaining('can read your medication names'), findsOneWidget);
      expect(find.textContaining('not a backup'), findsOneWidget);
      await tap(tester, 'Cancel');

      expect(files, isEmpty);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets("backing out of Android's save dialog is not an error", (tester) async {
      onSaveCsv = (_) async => null;
      await tester.runAsync(() async => addDose(await addMed('Alpha'), daysAgo(1, 9)));
      await pumpHistory(tester, find.text('Export'));
      await tap(tester, 'Export');
      await tap(tester, 'Save as…');
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('a file that could not be written is never called saved', (tester) async {
      onSaveCsv = (_) async =>
          throw PlatformException(code: 'backup_io', message: 'No space left on device');
      await tester.runAsync(() async => addDose(await addMed('Alpha'), daysAgo(1, 9)));
      await pumpHistory(tester, find.text('Export'));
      await tap(tester, 'Export');
      await tap(tester, 'Save as…');
      expect(
        find.textContaining(RegExp("Couldn't save the file.*No space left on device")),
        findsOneWidget,
      );
      expect(find.text('File saved.'), findsNothing);
    });

    testWidgets('an empty history has nothing to export', (tester) async {
      await pumpHistory(tester, find.text('No past doses yet'));
      expect(find.text('Export'), findsNothing);
    });
  });
}
