import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/backup_page.dart';

/// Back up now must write the file once every native answer is in the database.
/// A failed acknowledgement leaves that answer for the next drain. A failed
/// store must still leave today's file unchanged.
///
/// Own file on purpose: BackupService's serial-run guard is rooted in the zone
/// of the first widget test that touches it.
void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_backup_drain')).path);
  });

  Future<void> waitUntil(WidgetTester tester, Finder finder) async {
    for (var i = 0; i < 400 && finder.evaluate().isEmpty; i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await tester.pumpAndSettle();
  }

  Future<int> addPendingDose() async {
    final db = DoseDatabase.instance;
    final med = await db.upsertMedication(const Medication(
        name: 'Drain', timesOfDay: [540], daysOfWeek: Medication.everyDay));
    return (await db.ensureDose(med, DateTime(2026, 12, 20, 9)))!;
  }

  testWidgets(
      'Back up now writes the file when the answer is stored but acknowledgement fails',
      (tester) async {
    late int doseId;
    await tester.runAsync(() async => doseId = await addPendingDose());
    final written = <String>[];
    var acks = 0;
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
        'ackPendingAction' => () {
            acks++;
            throw PlatformException(code: 'ack_failed');
          }(),
        'writeBackup' => written.add((call.arguments as Map)['name'] as String),
        'listBackups' => <Object?>[],
        'outstandingDismissedThrough' => 0,
        _ => null,
      },
    );

    await tester.pumpWidget(MaterialApp(home: BackupPage(scheduler: DoseScheduler())));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Back up now'));
    await waitUntil(tester, find.text('Backed up'));

    expect(written, isNotEmpty, reason: 'the stored answer belongs in the file');
    expect(acks, 1, reason: 'the native answer stays for the next drain');
    expect(
      (await tester.runAsync(() => DoseDatabase.instance.dose(doseId)))!.status,
      DoseStatus.taken,
    );
    expect(find.textContaining('could not be stored'), findsNothing);
  });

  testWidgets(
      'Back up now leaves the file unchanged when an answer cannot be stored',
      (tester) async {
    late int doseId;
    await tester.runAsync(() async {
      doseId = await addPendingDose();
      await (await DoseDatabase.instance.database).execute('''
        CREATE TRIGGER no_writes BEFORE UPDATE ON doses
        BEGIN SELECT RAISE(ABORT, 'simulated disk error'); END
      ''');
    });
    addTearDown(() async => (await DoseDatabase.instance.database)
        .execute('DROP TRIGGER IF EXISTS no_writes'));
    final written = <String>[];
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
        'writeBackup' => written.add((call.arguments as Map)['name'] as String),
        'listBackups' => <Object?>[],
        'outstandingDismissedThrough' => 0,
        _ => null,
      },
    );

    await tester.pumpWidget(MaterialApp(home: BackupPage(scheduler: DoseScheduler())));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Back up now'));
    await waitUntil(tester, find.textContaining('could not be stored'));

    expect(written, isEmpty);
    expect(
      (await tester.runAsync(() => DoseDatabase.instance.dose(doseId)))!.status,
      DoseStatus.pending,
    );
  });
}
