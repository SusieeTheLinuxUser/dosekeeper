import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/backup_format.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/backup_page.dart';

/// Back up now must write the file once the native answer is in the database,
/// even when Android cannot acknowledge it. The answer stays for the next drain.
///
/// Own file on purpose: BackupService's serial-run guard and DoseDatabase's
/// connection are rooted in the first test that opens them.
void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_backup_ack_fail'))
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
      'Back up now writes the stored answer when acknowledgement fails',
      (tester) async {
    late int doseId;
    await tester.runAsync(() async {
      final db = DoseDatabase.instance;
      final med = await db.upsertMedication(const Medication(
          name: 'Drain', timesOfDay: [540], daysOfWeek: Medication.everyDay));
      doseId = (await db.ensureDose(med, DateTime(2026, 12, 20, 9)))!;
    });
    String? written;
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
        'writeBackup' => written = (call.arguments as Map)['content'] as String,
        'listBackups' => <Object?>[],
        'outstandingDismissedThrough' => 0,
        _ => null,
      },
    );

    await tester.pumpWidget(MaterialApp(home: BackupPage(scheduler: DoseScheduler())));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Back up now'));
    await waitUntil(tester, find.text('Backed up'));

    expect(find.text('Backed up'), findsOneWidget);
    expect(find.textContaining('could not be stored'), findsNothing);
    expect(written, isNotNull, reason: 'the stored answer belongs in the file');
    expect(Backup.decode(written!).doses.single.status, DoseStatus.taken);
    expect(acks, 1, reason: 'the native answer stays for the next drain');
    expect(
      (await tester.runAsync(() => DoseDatabase.instance.dose(doseId)))!.status,
      DoseStatus.taken,
    );
  });
}
