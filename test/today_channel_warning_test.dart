import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/today_page.dart';

/// A blocked "Medication alarms" notification channel is the one self-diagnosis gap
/// left on the Today screen: with permission granted and the Android 14+ full-screen
/// switch on, a channel the user (or an OEM) switched off still silently drops the
/// ringing notification -- and with it the lockscreen takeover -- while the audio
/// rings. The card must warn, and its Fix must open that channel's own settings.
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
        (await Directory.systemTemp.createTemp('dosekeeper_channel_warning_test'))
            .path);
  });

  testWidgets(
      'a blocked "Medication alarms" channel warns, and Fix opens that channel\'s settings',
      (tester) async {
    // Everything is fine except the channel itself being off.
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
            'isAlarmChannelBlocked' => true,
            'isBatteryLow' => false,
            'backupStatus' => <String, Object?>{'folderName': 'Backups'},
            'openAlarmChannelSettings' => () {
                opens++;
                return null;
              }(),
            _ => null,
          },
    );
    await tester.pumpWidget(
        MaterialApp(home: TodayPage(scheduler: DoseScheduler())));
    for (var i = 0;
        i < 400 && find.textContaining('channel is off').evaluate().isEmpty;
        i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(find.textContaining('The "Medication alarms" channel is off'),
        findsOneWidget,
        reason: 'precondition: the channel warning card is up');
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

    expect(opens, 1, reason: 'the Fix tap opened that channel\'s own settings');
    expect(find.textContaining('channel is off'), findsOneWidget,
        reason: 'still blocked in the fake, so the card honestly stays');
    expect(tester.takeException(), isNull);
  });
}
