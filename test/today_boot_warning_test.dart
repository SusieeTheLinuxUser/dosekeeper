import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/today_page.dart';

/// After a restart whose boot re-arm never ran (OEM "auto-launch" off), every alarm
/// was off until the app was opened. Nothing said so; the card must, and its Fix
/// must open the app's details page, where auto-launch is switched on.
///
/// Own file on purpose: BackupService is a singleton whose serial-run guard is
/// rooted in the zone of the first widget test that touches it (see the comment
/// above widget_test.dart's screen-reader group), so a TodayPage test that completes
/// full refreshes can only share a process with tests that never do.
void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    // Temp databases path, so nothing touches a real one (same as rearm_test).
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_boot_warning_test'))
            .path);
  });

  testWidgets(
      'a restart whose boot re-arm never ran warns, and Fix opens the app details',
      (tester) async {
    // Everything is fine except the last restart's re-arm never running.
    var opens = 0;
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
            'isAlarmChannelBlocked' => false,
            'bootRearmStale' => true,
            'isBatteryLow' => false,
            'backupStatus' => <String, Object?>{'folderName': 'Backups'},
            'openAppDetails' => () {
                opens++;
                return null;
              }(),
            _ => null,
          },
    );
    await tester.pumpWidget(
        MaterialApp(home: TodayPage(scheduler: DoseScheduler())));
    for (var i = 0;
        i < 400 && find.textContaining("wasn't allowed to start").evaluate().isEmpty;
        i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(find.textContaining("wasn't allowed to start"), findsOneWidget,
        reason: 'precondition: the boot warning card is up');
    expect(find.textContaining('Notifications are off'), findsNothing,
        reason: 'permission is granted, so that card stays hidden');
    expect(find.textContaining('Full-screen alarms are off'), findsNothing);

    await tester.tap(find.text('Fix'));
    // The handler waits a second before refreshing, in test fake time.
    await tester.pump(const Duration(seconds: 1));
    for (var i = 0; i < 50 && opens == 0; i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(opens, 1, reason: 'the Fix tap opened the app details page');
    expect(find.textContaining("wasn't allowed to start"), findsOneWidget,
        reason: 'still blocked in the fake, so the card honestly stays');
    expect(tester.takeException(), isNull);
  });
}
