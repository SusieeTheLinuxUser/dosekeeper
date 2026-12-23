import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/today_page.dart';

/// The other failure order of a Taken tap: the mark saves, then cancelling the
/// dose's alarm throws. The dose IS taken -- the tile must show it -- but its
/// alarm may still ring, and the user must be told exactly that. Before the
/// fix one throw escaped unhandled, left the tile as pending, and the user had
/// no idea whether anything happened.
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
        (await Directory.systemTemp.createTemp('dosekeeper_mark_alarm_test'))
            .path);
  });

  testWidgets(
      'a mark whose alarm cancel fails still shows Taken, and says the alarm may ring',
      (tester) async {
    var failCancel = false;
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async {
        calls.add(call.method);
        if (call.method == 'cancelDose' && failCancel) {
          throw PlatformException(code: 'cancel_failed', message: 'simulated');
        }
        return switch (call.method) {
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
        };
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

    failCancel = true;
    calls.clear();
    await tester.tap(find.widgetWithText(FilledButton, 'Taken'));
    for (var i = 0;
        i < 400 &&
            find.textContaining('its alarm may still ring').evaluate().isEmpty;
        i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(find.text('Marked as taken, but its alarm may still ring.'),
        findsOneWidget,
        reason: 'the taken state saved but the alarm is in doubt: say both');
    expect(calls.take(2), ['cancelDose', 'updateWidget'],
        reason: 'the widget is told before the sync: the app can be gone before that ends');
    // The snackbar shows before refresh() finishes; give its database work
    // real event-loop turns until the tile flips to the stored state.
    for (var i = 0;
        i < 400 &&
            find.widgetWithText(FilledButton, 'Taken').evaluate().isNotEmpty;
        i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(find.widgetWithText(FilledButton, 'Taken'), findsNothing,
        reason: 'the refresh must show the stored taken state');
    expect(find.byIcon(Icons.check_circle), findsOneWidget);
    final stored = await tester.runAsync(() => DoseDatabase.instance.dose(doseId!));
    expect(stored!.status, DoseStatus.taken,
        reason: 'the mark itself landed even though the cancel threw');
  });
}
