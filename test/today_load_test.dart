import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/today_page.dart';

/// The Today screen's first load must never spin forever: anything inside
/// refresh() throwing (a sqflite error such as a full disk) has to end in an
/// error with a Retry button, and a retry that works must clear it.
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
        (await Directory.systemTemp.createTemp('dosekeeper_today_load_test')).path);
  });

  testWidgets('a failed first load shows an error with Retry, and Retry recovers',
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
    var medId = 0;
    await tester.runAsync(() async {
      medId = await DoseDatabase.instance.upsertMedication(const Medication(
        name: 'Sertraline',
        timesOfDay: [540],
        daysOfWeek: Medication.everyDay,
      ));
      // Real sqflite failure: the doses table is gone (corruption, a botched
      // migration -- the same shape as a full disk). sync() dies materialising
      // tomorrow's dose, which is inside the 3-day horizon whatever time of day
      // this runs at.
      final db = await DoseDatabase.instance.database;
      await db.execute('DROP TABLE doses');
    });
    await tester.pumpWidget(
        MaterialApp(home: TodayPage(scheduler: DoseScheduler())));
    // The page syncs and loads on the real event loop; alternate real turns and
    // fake-clock pumps until the error renders.
    for (var i = 0;
        i < 400 &&
            find.textContaining("Couldn't load today's doses").evaluate().isEmpty;
        i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }

    expect(find.byType(CircularProgressIndicator), findsNothing,
        reason: 'one failed load must not leave the page on a spinner');
    expect(find.textContaining("Couldn't load today's doses"), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);

    expect(find.textContaining('still set'), findsNothing,
        reason: 'a failed load cannot know whether every alarm was armed');
    // Put the table back and add a dose inside today's window (taken, so the
    // tile shows whatever time this runs at): the retry must recover.
    await tester.runAsync(() async {
      final db = await DoseDatabase.instance.database;
      await db.execute('''
        CREATE TABLE doses (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          medication_id INTEGER NOT NULL,
          scheduled_at INTEGER NOT NULL,
          status TEXT NOT NULL DEFAULT 'pending',
          actioned_at INTEGER,
          fired_at INTEGER,
          UNIQUE (medication_id, scheduled_at),
          FOREIGN KEY (medication_id) REFERENCES medications (id) ON DELETE CASCADE
        )
      ''');
      await db.execute('CREATE INDEX idx_doses_scheduled ON doses (scheduled_at)');
      final now = DateTime.now();
      final doseId = await DoseDatabase.instance
          .ensureDose(medId, DateTime(now.year, now.month, now.day, 9));
      await DoseDatabase.instance.setDoseStatus(doseId!, DoseStatus.taken);
    });
    await tester.tap(find.text('Retry'));
    for (var i = 0; i < 400 && find.byType(ListTile).evaluate().isEmpty; i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }

    expect(find.byType(ListTile), findsOneWidget,
        reason: 'a retry that works must show the doses again');
    expect(find.textContaining("Couldn't load today's doses"), findsNothing,
        reason: 'a successful refresh clears the error');
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });
}
