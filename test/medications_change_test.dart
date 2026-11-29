import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/medications_page.dart';

/// After a save or a delete, the list must always refresh -- even when the
/// alarm sync right after it throws -- and the user must hear that the change
/// was saved but the alarms couldn't be updated. Before the fix one throw in
/// sync() skipped the refresh and failed silently.
///
/// Own file on purpose: it never touches BackupService or TodayPage (see the
/// comment above widget_test.dart's screen-reader group).
void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    // Temp databases path, so nothing touches a real one (same as rearm_test).
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_meds_change_test'))
            .path);
  });

  /// Everything a sync() touches outside the database is faked; the flag makes
  /// one sync die in its very first await (the way a native error arrives),
  /// after the save or delete itself has already gone through.
  void mockAlarms(WidgetTester tester, {required bool Function() failSync}) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async {
        if (call.method == 'readPendingActions' && failSync()) {
          throw PlatformException(code: 'sync_failed', message: 'simulated');
        }
        return switch (call.method) {
          'scheduleDose' => true,
          'readPendingActions' => <Object?>[],
          'readFiredEvents' => <Object?>[],
          'outstandingDismissedThrough' => 0,
          'cancelDose' => true,
          _ => null,
        };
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

  Future<void> addNineOClock(WidgetTester tester) async {
    await tester.tap(find.text('Add time'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
  }

  testWidgets(
      'a save whose alarm sync fails still refreshes the list and says so',
      (tester) async {
    var failSync = true;
    mockAlarms(tester, failSync: () => failSync);
    await tester.pumpWidget(
        MaterialApp(home: MedicationsPage(scheduler: DoseScheduler())));
    await waitUntil(tester, find.text('No medications yet'));

    // Save a medication through the real editor flow.
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField).first, 'Sertraline');
    await addNineOClock(tester);
    await tester.tap(find.ancestor(
        of: find.byIcon(Icons.check), matching: find.byType(IconButton)));
    await waitUntil(
        tester, find.textContaining("Change saved, but alarms couldn't be updated"));

    expect(find.textContaining("Change saved, but alarms couldn't be updated"),
        findsOneWidget,
        reason: 'a failed alarm sync must be visible, not silent');
    expect(find.textContaining('Sertraline'), findsOneWidget,
        reason: 'the list must refresh even though sync threw');
  });

  testWidgets(
      'a delete whose alarm sync fails still refreshes the list and says so',
      (tester) async {
    var failSync = false;
    mockAlarms(tester, failSync: () => failSync);
    // DoseDatabase is a singleton shared across this file's tests; clear what
    // the save test wrote so exactly one card is on screen.
    await tester.runAsync(() async {
      final conn = await DoseDatabase.instance.database;
      await conn.delete('doses');
      await conn.delete('medications');
    });
    await tester.runAsync(() => DoseDatabase.instance.upsertMedication(
        const Medication(
            name: 'Sertraline',
            timesOfDay: [540],
            daysOfWeek: Medication.everyDay)));
    await tester.pumpWidget(
        MaterialApp(home: MedicationsPage(scheduler: DoseScheduler())));
    await waitUntil(tester, find.textContaining('Sertraline'));

    failSync = true;
    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await waitUntil(
        tester, find.textContaining("Change saved, but alarms couldn't be updated"));

    expect(find.textContaining("Change saved, but alarms couldn't be updated"),
        findsOneWidget,
        reason: 'a failed alarm sync must be visible, not silent');
    expect(find.text('No medications yet'), findsOneWidget,
        reason: 'the list must refresh even though sync threw');
  });
}
