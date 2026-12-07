import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/history_page.dart';

/// The History page: everything taken, newest first, grouped by day, filterable
/// by medication; read-only except deleting an as-needed log entry (with a
/// confirm dialog). Real SQLite via FFI; the page touches no platform channels.
void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_history_page_test')).path);
  });

  final db = DoseDatabase.instance;

  setUp(() async {
    final conn = await db.database;
    await conn.delete('prn_logs');
    await conn.delete('doses');
    await conn.delete('medications');
  });

  Future<T> run<T>(WidgetTester tester, Future<T> Function() f) async =>
      await tester.runAsync(f) as T;

  Future<void> pumpHistory(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: HistoryPage(scheduler: DoseScheduler())),
    ));
  }

  Future<void> waitFor(WidgetTester tester, Finder finder) async {
    for (var i = 0; i < 400 && finder.evaluate().isEmpty; i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(finder.evaluate(), isNotEmpty);
  }

  Future<void> waitForGone(WidgetTester tester, Finder finder) async {
    for (var i = 0; i < 400 && finder.evaluate().isNotEmpty; i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(finder.evaluate(), isEmpty);
  }

  testWidgets('lists doses and PRN logs grouped by day, newest first, and deletes a PRN entry',
      (tester) async {
    final schedId = await run(tester, () => db.upsertMedication(const Medication(
          name: 'Sertraline',
          dosage: '50mg',
          timesOfDay: [540],
          daysOfWeek: Medication.everyDay,
        )));
    final prnId = await run(tester, () => db.upsertMedication(const Medication(
          name: 'Pain relief',
          timesOfDay: [],
          daysOfWeek: {},
          asNeeded: true,
        )));
    await tester.runAsync(() async {
      await db.ensureDose(schedId, DateTime(2026, 12, 6, 9, 0));
      final d = (await db.allDoses()).single;
      await db.setDoseStatus(d.id!, DoseStatus.taken, at: DateTime(2026, 12, 6, 9, 7));
      await db.insertPrnLog(prnId, DateTime(2026, 12, 6, 15, 30));
      await db.insertPrnLog(prnId, DateTime(2026, 12, 5, 22, 0));
    });

    await pumpHistory(tester);
    await waitFor(tester, find.textContaining('Sertraline'));

    // Day headers, newest first; entries carry status/time and PRN marker.
    expect(find.text('Sunday, 6 December 2026'), findsOneWidget);
    expect(find.text('Saturday, 5 December 2026'), findsOneWidget);
    expect(find.textContaining('09:00 scheduled · Taken at 09:07'), findsOneWidget);
    expect(find.textContaining('15:30 · as needed'), findsOneWidget);
    expect(find.textContaining('22:00 · as needed'), findsOneWidget);
    // Scheduled doses have no delete button; PRN entries do (two of them).
    expect(find.byIcon(Icons.delete_outline), findsNWidgets(2));

    // Delete the newer PRN entry via its button + confirm dialog.
    await tester.tap(find.byIcon(Icons.delete_outline).first);
    await waitFor(tester, find.text('Delete this entry?'));
    await tester.tap(find.text('Delete'));
    for (var i = 0; i < 400; i++) {
      final logs = await run(tester, () => db.prnLogsForMedication(prnId));
      if (logs.length == 1) break;
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    final logs = await run(tester, () => db.prnLogsForMedication(prnId));
    expect(logs, hasLength(1));
    expect(logs.single.takenAt, DateTime(2026, 12, 5, 22, 0),
        reason: 'the newer entry (15:30) is the one deleted');
    await waitForGone(tester, find.textContaining('15:30 · as needed'));
    expect(find.textContaining('22:00 · as needed'), findsOneWidget);
    // The scheduled dose is untouched.
    expect(await run(tester, () => db.allDoses()), hasLength(1));
  });

  testWidgets('cancelling the delete dialog keeps the entry', (tester) async {
    final prnId = await run(tester, () => db.upsertMedication(const Medication(
          name: 'Pain relief',
          timesOfDay: [],
          daysOfWeek: {},
          asNeeded: true,
        )));
    await tester.runAsync(
        () => db.insertPrnLog(prnId, DateTime(2026, 12, 6, 15, 30)));

    await pumpHistory(tester);
    await waitFor(tester, find.textContaining('as needed'));
    await tester.tap(find.byIcon(Icons.delete_outline));
    await waitFor(tester, find.text('Delete this entry?'));
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(await run(tester, () => db.prnLogsForMedication(prnId)), hasLength(1));
    expect(find.textContaining('15:30 · as needed'), findsOneWidget);
  });

  testWidgets('the medication filter shows only that medication', (tester) async {
    final aId = await run(tester, () => db.upsertMedication(const Medication(
          name: 'Alpha',
          timesOfDay: [540],
          daysOfWeek: Medication.everyDay,
        )));
    final bId = await run(tester, () => db.upsertMedication(const Medication(
          name: 'Beta',
          timesOfDay: [],
          daysOfWeek: {},
          asNeeded: true,
        )));
    await tester.runAsync(() async {
      await db.ensureDose(aId, DateTime(2026, 12, 6, 9, 0));
      await db.insertPrnLog(bId, DateTime(2026, 12, 6, 15, 30));
    });

    await pumpHistory(tester);
    await waitFor(tester, find.textContaining('Alpha'));
    expect(find.textContaining('Beta'), findsOneWidget);

    // Open the filter dropdown and pick Beta (the menu item is the last
    // 'Beta' in the tree -- the overlay sits after the page).
    await tester.tap(find.byType(DropdownButton<int?>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Beta').last);
    await tester.pumpAndSettle();
    await waitForGone(tester, find.textContaining('Alpha'));

    expect(find.textContaining('Alpha'), findsNothing,
        reason: 'the filter hides other medications entirely');
    expect(find.textContaining('15:30 · as needed'), findsOneWidget);
    expect(find.byIcon(Icons.delete_outline), findsOneWidget,
        reason: 'the filtered PRN entry is still deletable');
  });

  testWidgets('an empty history says so instead of looking broken', (tester) async {
    await pumpHistory(tester);
    await waitFor(tester, find.text('Nothing logged yet'));
  });
}
