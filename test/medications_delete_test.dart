import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/medications_page.dart';

/// A delete that fails halfway must not look like a successful one. The two
/// awaits in _delete fail in two orders, and each leaves a different truth:
/// - the delete fails after the alarm cancel: the alarms WERE turned off and
///   the medication stays listed. Its dose rows are untouched (still pending),
///   so the next sync re-arms them.
/// - the alarm cancel fails first: nothing was deleted, and the alarm state is
///   unknown (some may be off) -- the same next sync restores all of them.
/// Before the fix either throw escaped unhandled: no message at all.
///
/// Own file (like medications_change_test.dart): MedicationsPage never touches
/// BackupService, so its full-refresh tests can share one process.
void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    // Temp databases path, so nothing touches a real one (same as rearm_test).
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_meds_delete_test'))
            .path);
  });

  // Everything a refresh or sync touches outside the database is faked; the
  // failures below are real sqflite failures (a dropped table, an aborting
  // trigger), the way a full disk kills one statement but not the rest.
  void mockAlarms(WidgetTester tester) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async => switch (call.method) {
          'scheduleDose' => true,
            'readPendingActions' => <Object?>[],
            'readFiredEvents' => <Object?>[],
            'outstandingDismissedThrough' => 0,
            'cancelDose' => true,
            _ => null,
          },
    );
  }

  Future<void> waitUntil(WidgetTester tester, Finder finder) async {
    for (var i = 0; i < 400 && finder.evaluate().isEmpty; i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await tester.pumpAndSettle();
  }

  Future<void> resetTables(WidgetTester tester) async {
    await tester.runAsync(() async {
      final conn = await DoseDatabase.instance.database;
      await conn.execute('DROP TRIGGER IF EXISTS med_delete_aborts');
      await conn.delete('doses');
      await conn.delete('medications');
    });
  }

  testWidgets(
      'a delete whose write fails after the cancel says nothing changed once sync re-arms',
      (tester) async {
    final cancelled = <Object?>[];
    final armed = <Object?>[];
    mockAlarms(tester);
    await tester.runAsync(() async {
      final medId = await DoseDatabase.instance.upsertMedication(const Medication(
          name: 'Sertraline',
          timesOfDay: [540],
          daysOfWeek: Medication.everyDay));
      // A future dose the cancel can turn off, the way every armed alarm of a
      // real medication is turned off before its row is deleted. On the med's
      // own 09:00 schedule, so the orphan pass sees it as a real dose.
      final now = DateTime.now();
      await DoseDatabase.instance
          .ensureDose(medId, DateTime(now.year, now.month, now.day + 2, 9));
    });
    // The alarms channel records what the cancel turned off.
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async {
        if (call.method == 'cancelDose') {
          cancelled.add((call.arguments as Map)['doseId']);
          return true;
        }
        if (call.method == 'scheduleDose') {
          armed.add((call.arguments as Map)['doseId']);
          return true;
        }
        return switch (call.method) {
          'scheduleDose' => true,
          'readPendingActions' => <Object?>[],
          'readFiredEvents' => <Object?>[],
          'outstandingDismissedThrough' => 0,
          _ => null,
        };
      },
    );
    await tester.pumpWidget(
        MaterialApp(home: MedicationsPage(scheduler: DoseScheduler())));
    await waitUntil(tester, find.textContaining('Sertraline'));

    // The delete write dies: any UPDATE flagging a medication deleted aborts,
    // the way a full disk kills one statement. The cancel before it went
    // through and turned its alarm off.
    await tester.runAsync(() async {
      final conn = await DoseDatabase.instance.database;
      await conn.execute('''
        CREATE TRIGGER med_delete_aborts BEFORE UPDATE ON medications
        WHEN NEW.deleted = 1
        BEGIN
          SELECT RAISE(ABORT, 'simulated disk error');
        END
      ''');
    });

    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await waitUntil(
        tester, find.textContaining("Couldn't delete. Nothing was changed"));

    expect(find.textContaining("Couldn't delete. Nothing was changed"),
        findsOneWidget,
        reason: 'the sync after the failed delete re-armed the cancelled alarm, so nothing changed');
    expect(cancelled, hasLength(1),
        reason: 'precondition made real: the cancel turned the dose alarm off');
    expect(armed, contains(cancelled.single),
        reason: 'the sync after the failed delete armed the cancelled dose again');
    expect(find.textContaining('Sertraline'), findsOneWidget,
        reason: 'the delete failed, so the medication stays listed');
    final meds = await tester.runAsync(() => DoseDatabase.instance.medications());
    expect(meds, hasLength(1));
    expect(meds!.single.deleted, isFalse, reason: 'the flag write must not have landed');
  });

  testWidgets(
      'a delete that fails while sync is broken too says its alarms may be off',
      (tester) async {
    mockAlarms(tester);
    await resetTables(tester);
    await tester.runAsync(() => DoseDatabase.instance.upsertMedication(
        const Medication(
            name: 'Sertraline',
            timesOfDay: [540],
            daysOfWeek: Medication.everyDay)));
    await tester.pumpWidget(
        MaterialApp(home: MedicationsPage(scheduler: DoseScheduler())));
    await waitUntil(tester, find.textContaining('Sertraline'));

    // The cancel's own database read dies before anything was cancelled or
    // deleted -- the way a full disk kills one statement.
    await tester.runAsync(
        () async => (await DoseDatabase.instance.database).execute('DROP TABLE doses'));

    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await waitUntil(
        tester, find.textContaining("Couldn't delete, and its alarms may be off"));

    expect(find.textContaining("Couldn't delete, and its alarms may be off"),
        findsOneWidget,
        reason: 'the sync after it failed too, so the alarms may really be off');
    expect(find.textContaining('Sertraline'), findsOneWidget,
        reason: 'nothing was deleted, so the medication stays listed');
    final meds = await tester.runAsync(() => DoseDatabase.instance.medications());
    expect(meds, hasLength(1), reason: 'the medication row must survive');

    // Retry while sync is still broken keeps the failed-delete wording:
    // "Change saved" would be false, nothing was deleted.
    await tester.tap(find.text('Retry'));
    // let the old snackbar leave first, so the wait below sees the new one
    await tester.pumpAndSettle();
    await waitUntil(tester, find.textContaining("Couldn't delete, and its alarms may be off"));
    expect(find.textContaining("Couldn't delete, and its alarms may be off"), findsOneWidget);
    expect(find.textContaining('Change saved'), findsNothing);
  });
}
