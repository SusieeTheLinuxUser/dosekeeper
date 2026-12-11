import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/today_page.dart';

/// Tapping a warning card's Fix button must never fail silently. The handlers
/// await an AlarmBridge call (open a settings screen, request a permission)
/// before refreshing; one throw there (an OEM build without the screen, a
/// native error) used to escape unhandled, skip the refresh, and leave the
/// card with no word of what happened.
///
/// Own file on purpose: BackupService is a singleton whose serial-run guard is
/// rooted in the zone of the first widget test that touches it (see the
/// comment above widget_test.dart's screen-reader group), and this test
/// completes full refreshes.
void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    // Temp databases path, so nothing touches a real one (same as rearm_test).
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_warning_fail_test'))
            .path);
  });

  testWidgets('a Fix tap whose native call throws still refreshes and stays honest',
      (tester) async {
    // The permission read answers "off" so the notifications warning card
    // shows, and the Fix's own call throws, the way a native error arrives.
    var fixAttempts = 0;
    var syncs = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async => switch (call.method) {
            'scheduleDose' => true,
            'readPendingActions' => () {
                syncs++;
                return <Object?>[];
              }(),
            'readFiredEvents' => <Object?>[],
            'outstandingDismissedThrough' => 0,
            'canScheduleExact' => true,
            'isIgnoringBatteryOptimizations' => true,
            'hasNotificationPermission' => false,
            'canUseFullScreenIntent' => true,
            'isBatteryLow' => false,
            'backupStatus' => <String, Object?>{'folderName': 'Backups'},
            'requestNotificationPermission' => () {
                fixAttempts++;
                throw PlatformException(code: 'simulated', message: 'boom');
              }(),
            _ => null,
          },
    );
    await tester.runAsync(() async {
      final medId = await DoseDatabase.instance.upsertMedication(const Medication(
          name: 'Sertraline',
          timesOfDay: [540],
          daysOfWeek: Medication.everyDay));
      final now = DateTime.now();
      await DoseDatabase.instance
          .ensureDose(medId, DateTime(now.year, now.month, now.day, 9));
    });
    await tester.pumpWidget(
        MaterialApp(home: TodayPage(scheduler: DoseScheduler())));
    for (var i = 0;
        i < 400 &&
            find.textContaining('Notifications are off').evaluate().isEmpty;
        i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(find.textContaining('Notifications are off'), findsOneWidget,
        reason: 'precondition: the warning card with its Fix button is up');
    expect(find.textContaining('The alarm will ring'), findsNothing,
        reason: 'the Android 12 fallback relies on notifications for sound too');
    final syncsBefore = syncs;

    await tester.tap(find.text('Fix'));
    // The handler waits a second before refreshing, in test fake time.
    await tester.pump(const Duration(seconds: 1));
    for (var i = 0; i < 50 && syncs == syncsBefore; i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(fixAttempts, 1, reason: 'the Fix tap reached the native call');
    expect(syncs, greaterThan(syncsBefore),
        reason: 'the refresh after the fix attempt must still run -- before '
            'the fix the throw skipped it');
    expect(find.textContaining('Notifications are off'), findsOneWidget,
        reason: 'the permission is still off, so the card honestly stays');
    expect(tester.takeException(), isNull,
        reason: 'the failed fix attempt must not escape as an unhandled error');
  });
}
