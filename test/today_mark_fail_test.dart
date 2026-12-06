import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/today_page.dart';

/// A tap on Taken/Skip whose database write throws must not look successful:
/// the tile must say "Couldn't mark the dose. Try again." and refresh, so the
/// tile shows the state that is actually stored. Before the fix one throw
/// escaped unhandled, left the tile as it was, and the user believed the dose
/// was marked.
///
/// The failure is a real sqflite error: a trigger aborts any UPDATE that marks
/// a dose taken/skipped. Only the mark dies -- sync and refresh still work, so
/// the test can see the tile return to the stored state.
///
/// Own file on purpose: BackupService is a singleton whose serial-run guard is
/// rooted in the zone of the first widget test that touches it (see the
/// comment above widget_test.dart's screen-reader group), so a TodayPage test
/// that completes a full refresh can only share a process with tests that
/// never do.
void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    // Temp databases path, so nothing touches a real one (same as rearm_test).
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_mark_fail_test'))
            .path);
  });

  testWidgets(
      'a mark that fails to save says so and the tile shows the stored state',
      (tester) async {
    // Everything refresh() touches outside the database is faked, as in the
    // screen-reader group of widget_test.dart.
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async => switch (call.method) {
            'scheduleDose' => true,
            'readPendingActions' => <Object?>[],
            'readFiredEvents' => <Object?>[],
            'outstandingDismissedThrough' => 0,
            'canScheduleExact' => true,
            'isIgnoringBatteryOptimizations' => true,
            'hasNotificationPermission' => true,
            'canUseFullScreenIntent' => true,
            'isBatteryLow' => false,
            'backupStatus' => <String, Object?>{'folderName': 'Backups'},
            _ => null,
          },
    );
    int? doseId;
    await tester.runAsync(() async {
      final medId = await DoseDatabase.instance.upsertMedication(const Medication(
        name: 'Sertraline',
        timesOfDay: [540],
        daysOfWeek: Medication.everyDay,
      ));
      final now = DateTime.now();
      doseId = await DoseDatabase.instance
          .ensureDose(medId, DateTime(now.year, now.month, now.day, 9));
    });
    // Scaffold(body:) mirrors the app: TodayPage itself builds no Scaffold
    // (HomeShell's does, main.dart), and a SnackBar needs a Scaffold to render.
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: TodayPage(scheduler: DoseScheduler()))));
    // The page syncs and loads on the real event loop; alternate real turns and
    // fake-clock pumps until the dose tile renders.
    for (var i = 0;
        i < 400 && find.widgetWithText(FilledButton, 'Taken').evaluate().isEmpty;
        i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }

    // Real sqflite failure for exactly the mark: any UPDATE marking a dose
    // taken/skipped aborts, the way a full disk can kill one statement while
    // the rest of the database still works.
    await tester.runAsync(() async {
      final db = await DoseDatabase.instance.database;
      await db.execute('''
        CREATE TRIGGER dose_mark_aborts BEFORE UPDATE ON doses
        WHEN NEW.status IN ('taken', 'skipped')
        BEGIN
          SELECT RAISE(ABORT, 'simulated disk error');
        END
      ''');
    });

    await tester.tap(find.widgetWithText(FilledButton, 'Taken'));
    for (var i = 0;
        i < 400 &&
            find.textContaining("Couldn't mark the dose").evaluate().isEmpty;
        i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(find.text("Couldn't mark the dose. Try again."), findsOneWidget,
        reason: 'a failed mark must say so instead of looking successful');
    expect(find.widgetWithText(FilledButton, 'Taken'), findsOneWidget,
        reason: 'the mark never saved, so the tile must still offer the '
            'buttons: the stored state is unchanged');
    expect(find.textContaining("Couldn't load today's doses"), findsNothing,
        reason: 'only the mark failed; the refresh itself still worked');
    final stored = await tester.runAsync(() => DoseDatabase.instance.dose(doseId!));
    expect(stored!.status, DoseStatus.pending,
        reason: 'the mark must not have landed');
  });
}
