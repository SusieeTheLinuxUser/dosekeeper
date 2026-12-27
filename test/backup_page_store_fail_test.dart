import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/backup_page.dart';

/// Back up now must leave today's file unchanged when a native answer cannot
/// be stored. A timeout waiting for that message is a failure.
///
/// Own file on purpose: BackupService's serial-run guard and DoseDatabase's
/// connection are rooted in the first test that opens them.
void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_backup_store_fail'))
            .path);
  });

  Future<void> waitUntil(WidgetTester tester, Finder finder) async {
    for (var i = 0; i < 400 && finder.evaluate().isEmpty; i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(finder, findsOneWidget, reason: 'timed out waiting for the page');
    await tester.pumpAndSettle();
  }

  testWidgets(
      'Back up now leaves the file unchanged when an answer cannot be stored',
      (tester) async {
    late int doseId;
    await tester.runAsync(() async {
      final db = DoseDatabase.instance;
      final med = await db.upsertMedication(const Medication(
          name: 'Drain', timesOfDay: [540], daysOfWeek: Medication.everyDay));
      doseId = (await db.ensureDose(med, DateTime(2026, 12, 20, 9)))!;
      await (await db.database).execute('''
        CREATE TRIGGER no_writes BEFORE UPDATE ON doses
        BEGIN SELECT RAISE(ABORT, 'simulated disk error'); END
      ''');
    });
    addTearDown(() async => (await DoseDatabase.instance.database)
        .execute('DROP TRIGGER IF EXISTS no_writes'));
    String? written;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async => switch (call.method) {
        'backupStatus' => <String, Object?>{'folderName': 'Backups'},
        'googleBackupEnabled' => false,
        'readPendingActions' => [
            {
              'doseId': doseId,
              'action': 'TAKEN',
              'at': DateTime(2026, 12, 20, 9, 5).millisecondsSinceEpoch,
            }
          ],
        'writeBackup' => written = (call.arguments as Map)['content'] as String,
        'listBackups' => <Object?>[],
        'outstandingDismissedThrough' => 0,
        _ => null,
      },
    );

    await tester.pumpWidget(MaterialApp(home: BackupPage(scheduler: DoseScheduler())));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Back up now'));
    await waitUntil(
      tester,
      find.text("Today's backup was left unchanged: the latest answers "
          'could not be stored.'),
    );

    expect(
      find.text("Today's backup was left unchanged: the latest answers "
          'could not be stored.'),
      findsOneWidget,
    );
    expect(find.text('Backed up'), findsNothing);
    expect(written, isNull, reason: 'a missing answer must not replace the file');
    expect(
      (await tester.runAsync(() => DoseDatabase.instance.dose(doseId)))!.status,
      DoseStatus.pending,
    );
  });
}
