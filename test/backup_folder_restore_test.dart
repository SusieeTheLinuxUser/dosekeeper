import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/backup_format.dart';
import 'package:dosekeeper/services/backup_service.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/backup_page.dart';

import 'full_database.dart';

/// Restoring from a folder that was just picked makes it the backup folder. What happens when
/// Android closes the app in between is in restore_app_closed_test.dart; this is the page.
///
/// Own file, and one test, on purpose: BackupService's serial-run guard is rooted in the zone of
/// the first widget test that touches it.
void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_folder_restore')).path);
  });

  testWidgets('a restore from a picked folder switches to it, now or later', (tester) async {
    String backupOf(String medicine) => Backup(
          exportedAt: DateTime(2026, 12, 19, 8),
          medications: [
            Medication(
                id: 1, name: medicine, timesOfDay: const [600], daysOfWeek: Medication.everyDay),
          ],
          doses: const [],
        ).encode();
    final folders = {
      'A': <String, String>{},
      'B': {'dosekeeper-backup-2026-12-19.json': backupOf('From B')},
      'C': {'dosekeeper-backup-2026-12-19.json': backupOf('From C')},
    };
    var active = 'A';
    String? picked, nextPick;
    var canSwitch = true;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async {
        final args = call.arguments is Map ? call.arguments as Map : const {};
        final folder = folders[args['pending'] == true ? picked : active];
        switch (call.method) {
          case 'backupStatus':
            return {'folderName': active};
          case 'pickBackupFolder':
            picked = nextPick ?? picked;
            return nextPick == null ? null : {'folderName': nextPick};
          case 'listBackups':
            return [...folder!.keys];
          case 'readBackup':
            return folder![args['name']];
          case 'writeBackup':
            folder![args['name'] as String] = args['content'] as String;
            return true;
          case 'confirmBackupFolder':
            if (!canSwitch) throw PlatformException(code: 'backup_io', message: 'not saved');
            active = picked ?? active;
            picked = null;
            return true;
          case 'discardBackupFolder':
            picked = null;
            return true;
          case 'googleBackupEnabled':
            return false;
          case 'readPendingActions' || 'readFiredEvents':
            return const <Object?>[];
          case 'outstandingDismissedThrough':
            return 0;
          case 'scheduleDose' || 'cancelDose':
            return true;
          default:
            return null;
        }
      },
    );
    Future<void> pumpUntil(bool Function() done) async {
      for (var i = 0; i < 1200 && !done(); i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(done(), isTrue);
    }

    bool shows(String text) => find.textContaining(text).evaluate().length == 1;
    final pick = find.byIcon(Icons.folder_open);
    bool idle() => tester
        .widget<ButtonStyleButton>(find.ancestor(of: pick, matching: find.byType(FilledButton)))
        .enabled;
    Future<void> restoreFrom(String folder, {bool full = false}) async {
      nextPick = folder;
      await tester.tap(pick);
      await pumpUntil(() => shows('This folder has backups'));
      await tester.tap(find.widgetWithText(FilledButton, 'Restore'));
      await pumpUntil(() => shows('Replace everything') && !shows('This folder has backups'));
      await tester.tap(find.widgetWithText(FilledButton, 'Restore'));
      await pumpUntil(idle);
      if (full) {
        expect(shows('Storage is full'), isTrue);
        expect(shows('Free up space'), isTrue);
        expect(shows('Alarms re-armed'), isFalse);
      } else {
        await pumpUntil(() => shows('Alarms re-armed'));
      }
    }

    List<String> medicinesIn(String folder) => [
          for (final file in folders[folder]!.values)
            Backup.decode(file).medications.single.name,
        ];

    await tester.runAsync(() => DoseDatabase.instance.upsertMedication(const Medication(
        name: 'Phone', timesOfDay: [540], daysOfWeek: Medication.everyDay)));
    await tester.pumpWidget(MaterialApp(home: BackupPage(scheduler: DoseScheduler())));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Back up now'));
    await pumpUntil(() => shows('Backed up'));
    await pumpUntil(idle);
    expect(medicinesIn('A'), ['Phone']);

    ScaffoldMessenger.of(tester.element(pick)).clearSnackBars();
    await tester.pumpAndSettle();
    final freeSpace = await tester.runAsync(() async {
      final db = DoseDatabase.instance;
      await db.ensureDose((await db.medications()).single.id!, DateTime(2026, 12, 19, 9));
      return fillDatabase(await db.database);
    });
    await restoreFrom('B', full: true);
    expect((active, picked), ('A', null));
    expect(medicinesIn('B'), ['From B']);
    expect(medicinesIn('A'), ['Phone']);
    await tester.runAsync(freeSpace!);
    ScaffoldMessenger.of(tester.element(pick)).clearSnackBars();
    await tester.pumpAndSettle();
    await restoreFrom('B');
    expect(active, 'B');
    expect(medicinesIn('B'), ['From B', 'From B'], reason: 'the first backup goes there at once');
    expect(medicinesIn('A'), ['Phone'], reason: 'the last copy of what was on the phone');

    // Android can't save the switch. The data is back all the same, so the folder stays picked.
    ScaffoldMessenger.of(tester.element(pick)).clearSnackBars();
    await tester.pumpAndSettle();
    canSwitch = false;
    await restoreFrom('C');
    expect((active, picked), ('B', 'C'));
    expect(BackupService.instance.lastError, 'not saved', reason: 'Today shows it');
    expect(medicinesIn('B'), ['From B', 'From B'], reason: 'nothing goes to the old folder');

    // And it is switched to before another one can be picked: that one has no answer yet.
    canSwitch = true;
    nextPick = null; // backs out of the picker
    await tester.tap(pick);
    await tester.pump();
    await pumpUntil(idle);
    expect((active, picked), ('C', null));
    expect(tester.takeException(), isNull);
  });
}
