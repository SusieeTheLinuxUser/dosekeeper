import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/medications_page.dart';

/// A delete that fails halfway must not look like a successful one. _delete
/// writes the delete first, then cancels the alarms, and each failure leaves a
/// different truth:
/// - the write fails: no alarm was touched (not even a snooze of a dose past
///   its time, which sync never re-arms) and the medication stays listed.
/// - the write lands but the cancel fails: the medication is gone and one of
///   its alarms may still ring.
/// - the sync after a failed write fails too: the alarms may be off.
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
      'a delete whose write fails touches no alarm, not even a past dose\'s snooze',
      (tester) async {
    final cancelled = <Object?>[];
    mockAlarms(tester);
    await tester.runAsync(() async {
      // A dose an hour past its time, still pending: the one a snooze can be
      // ringing for. sync only arms future doses, so a cancel of this one
      // would never come back.
      final past = DateTime.now().subtract(const Duration(hours: 1));
      final medId = await DoseDatabase.instance.upsertMedication(Medication(
          name: 'Sertraline',
          timesOfDay: [past.hour * 60 + past.minute],
          daysOfWeek: Medication.everyDay));
      await DoseDatabase.instance.ensureDose(medId,
          DateTime(past.year, past.month, past.day, past.hour, past.minute));
    });
    // The alarms channel records what the cancel turned off.
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async {
        if (call.method == 'cancelDose') {
          cancelled.add((call.arguments as Map)['doseId']);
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
    // the way a full disk kills one statement.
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
        reason: 'the write failed before any alarm was touched');
    expect(cancelled, isEmpty,
        reason: 'a cancelled snooze of a past dose would never be re-armed');
    expect(find.textContaining('Sertraline'), findsOneWidget,
        reason: 'the delete failed, so the medication stays listed');
    final meds = await tester.runAsync(() => DoseDatabase.instance.medications());
    expect(meds, hasLength(1));
    expect(meds!.single.deleted, isFalse, reason: 'the flag write must not have landed');
  });

  testWidgets(
      'a failed delete whose sync had an alarm refused says its alarms may be off',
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

    // Android refuses every alarm from now on (e.g. its per-app limit), and
    // the delete write dies.
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async => switch (call.method) {
        'scheduleDose' => false,
        'readPendingActions' => <Object?>[],
        'readFiredEvents' => <Object?>[],
        'outstandingDismissedThrough' => 0,
        'cancelDose' => true,
        _ => null,
      },
    );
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
        tester, find.textContaining("Couldn't delete, and its alarms may be off"));

    expect(find.textContaining("Couldn't delete, and its alarms may be off"),
        findsOneWidget,
        reason: 'a refused alarm never rings, so the alarms are not all set');
    expect(find.textContaining('Nothing was changed'), findsNothing);
  });

  testWidgets(
      'a delete whose alarm cancel fails after the write says an alarm may still ring',
      (tester) async {
    mockAlarms(tester);
    await resetTables(tester);
    await tester.runAsync(() async {
      final medId = await DoseDatabase.instance.upsertMedication(const Medication(
          name: 'Sertraline',
          timesOfDay: [540],
          daysOfWeek: Medication.everyDay));
      final now = DateTime.now();
      await DoseDatabase.instance
          .ensureDose(medId, DateTime(now.year, now.month, now.day + 2, 9));
    });
    await tester.pumpWidget(
        MaterialApp(home: MedicationsPage(scheduler: DoseScheduler())));
    await waitUntil(tester, find.textContaining('Sertraline'));

    // Android refuses the first cancel (the delete's own); the sync after it
    // cancels the orphan fine.
    var cancels = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async => switch (call.method) {
        'cancelDose' when cancels++ == 0 =>
          throw PlatformException(code: 'cancel_failed'),
        'cancelDose' => true,
        'scheduleDose' => true,
        'readPendingActions' => <Object?>[],
        'readFiredEvents' => <Object?>[],
        'outstandingDismissedThrough' => 0,
        _ => null,
      },
    );

    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await waitUntil(tester, find.textContaining('Deleted, but some of its alarms may still ring'));

    expect(find.textContaining('Deleted, but some of its alarms may still ring'),
        findsOneWidget);
    expect(find.textContaining("Couldn't delete"), findsNothing,
        reason: 'the delete itself was saved');
    final meds = await tester.runAsync(() => DoseDatabase.instance.medications(includeDeleted: true));
    expect(meds!.single.deleted, isTrue);
  });

  testWidgets(
      'a delete whose cancel fails and whose sync has an alarm refused offers Retry',
      (tester) async {
    mockAlarms(tester);
    await resetTables(tester);
    await tester.runAsync(() async {
      final medId = await DoseDatabase.instance.upsertMedication(const Medication(
          name: 'Sertraline',
          timesOfDay: [540],
          daysOfWeek: Medication.everyDay));
      final now = DateTime.now();
      await DoseDatabase.instance
          .ensureDose(medId, DateTime(now.year, now.month, now.day + 2, 9));
      // Another medication the sync after the delete must arm.
      await DoseDatabase.instance.upsertMedication(const Medication(
          name: 'Vitamin D',
          timesOfDay: [600],
          daysOfWeek: Medication.everyDay));
    });
    await tester.pumpWidget(
        MaterialApp(home: MedicationsPage(scheduler: DoseScheduler())));
    await waitUntil(tester, find.textContaining('Sertraline'));

    // Android refuses every cancel and every new alarm.
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async => switch (call.method) {
        'cancelDose' => throw PlatformException(code: 'cancel_failed'),
        'scheduleDose' => false,
        'readPendingActions' => <Object?>[],
        'readFiredEvents' => <Object?>[],
        'outstandingDismissedThrough' => 0,
        _ => null,
      },
    );

    await tester.tap(find.byIcon(Icons.delete_outline).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await waitUntil(tester, find.textContaining("Deleted, but alarms couldn't all be updated"));

    expect(find.textContaining("Deleted, but alarms couldn't all be updated"),
        findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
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

    // The delete write dies, and so does every sync after it (no doses table)
    // -- the way a full disk kills statements.
    await tester.runAsync(() async {
      final conn = await DoseDatabase.instance.database;
      await conn.execute('''
        CREATE TRIGGER med_delete_aborts BEFORE UPDATE ON medications
        WHEN NEW.deleted = 1
        BEGIN
          SELECT RAISE(ABORT, 'simulated disk error');
        END
      ''');
      await conn.execute('DROP TABLE doses');
    });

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
