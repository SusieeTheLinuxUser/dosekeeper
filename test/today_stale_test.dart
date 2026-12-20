import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/today_page.dart';

/// After a good load, a later failed refresh (resume, tab switch, pull to
/// refresh all end in the same call) must keep the doses on screen and show a
/// small error banner -- never blank them and never claim "Nothing scheduled
/// today".
///
/// Own file on purpose: BackupService is a singleton whose serial-run guard is
/// rooted in the zone of the first widget test that touches it (see the comment
/// above widget_test.dart's screen-reader group), so a TodayPage test that
/// completes a full refresh can only share a process with tests that never do.
void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    // Temp databases path, so nothing touches a real one (same as rearm_test).
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_today_stale_test')).path);
  });

  testWidgets('a failed later refresh keeps the doses and shows an error banner',
      (tester) async {
    final scheduler = _FlakyScheduler();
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
    // A dose marked taken: its tile shows no matter what time the test runs at.
    await tester.runAsync(() async {
      final medId = await DoseDatabase.instance.upsertMedication(const Medication(
        name: 'Sertraline',
        timesOfDay: [540],
        daysOfWeek: Medication.everyDay,
      ));
      final now = DateTime.now();
      final doseId = await DoseDatabase.instance
          .ensureDose(medId, DateTime(now.year, now.month, now.day, 9));
      await DoseDatabase.instance.setDoseStatus(doseId!, DoseStatus.taken);
    });
    await tester.pumpWidget(
        MaterialApp(home: TodayPage(scheduler: scheduler)));
    // The page syncs and loads on the real event loop; alternate real turns and
    // fake-clock pumps until the dose tile renders.
    for (var i = 0; i < 400 && find.byType(ListTile).evaluate().isEmpty; i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }

    expect(find.textContaining('Sertraline'), findsOneWidget,
        reason: 'the first load must have worked');
    expect(find.textContaining("Couldn't load today's doses"), findsNothing);

    // The next refresh fails in sync(), the way resume / tab switch /
    // pull-to-refresh trigger it: the same unawaited refresh() call. sync()
    // arms the alarms before rethrowing, so the load goes on and the failure
    // shows as a banner above the kept doses.
    scheduler.failNextSync = true;
    tester.state<TodayPageState>(find.byType(TodayPage)).refresh();
    for (var i = 0;
        i < 400 &&
            find
                .textContaining("Couldn't finish the alarm refresh")
                .evaluate()
                .isEmpty;
        i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }

    expect(find.textContaining('Sertraline'), findsOneWidget,
        reason: 'a failed later refresh must not blank the loaded doses');
    expect(find.textContaining("Couldn't finish the alarm refresh"), findsOneWidget,
        reason: 'the sync failure must be visible as a banner, not silent');
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('Nothing scheduled today'), findsNothing,
        reason: 'the doses are still there; the page must not claim otherwise');
  });
}

/// sync() is refresh()'s first await and where a sqflite error realistically
/// surfaces; the flag makes one call die without touching the database.
class _FlakyScheduler extends DoseScheduler {
  bool failNextSync = false;

  @override
  Future<void> sync({DateTime? now, DateTime? classifyAt}) async {
    if (failNextSync) throw Exception('simulated sqflite failure');
    return super.sync(now: now, classifyAt: classifyAt);
  }
}
