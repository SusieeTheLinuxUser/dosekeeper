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

/// Picking a backup folder that already holds backups offers a restore before
/// the first backup can overwrite today's file. If the NEWEST file is damaged
/// (an interrupted write from an old version, a hand edit), that file must not
/// abort the whole pick -- the pending-folder finally would discard the picked
/// folder and the user could not even reach "keep this phone's data" from this
/// attempt. The flow must say why, offer the next-oldest file, and still reach
/// the keep-and-confirm path.
///
/// Own file on purpose: it completes a BackupService run (the serial-run guard
/// is rooted in the zone of the first widget test that touches it).
void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    // Temp databases path, so nothing touches a real one (same as rearm_test).
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_folder_damaged')).path);
  });

  // Real async (sqflite ffi, the channel mocks' futures) only progresses in
  // runAsync windows; timed pumps additionally advance route animations, so a
  // closing dialog really leaves the tree before the next one is tapped.
  Future<void> pumpUntil(
    WidgetTester tester,
    Finder finder, {
    int maxTurns = 300,
  }) async {
    for (var i = 0; i < maxTurns; i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 50));
      if (finder.evaluate().isNotEmpty) return;
    }
    fail('condition not reached');
  }

  Future<void> pumpUntilExactlyOne(
    WidgetTester tester,
    Finder finder, {
    int maxTurns = 300,
  }) async {
    for (var i = 0; i < maxTurns; i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 50));
      if (finder.evaluate().length == 1) return;
    }
    fail('condition not reached');
  }

  testWidgets(
      'a damaged newest backup file is skipped with a reason; the pick still '
      'reaches keep-and-confirm instead of discarding the folder', (tester) async {
    var confirmed = false;
    var discarded = false;
    var wrote = false;
    const newest = 'dosekeeper-backup-2026-12-20.json';
    const older = 'dosekeeper-backup-2026-12-19.json';
    final healthy = Backup(
      exportedAt: DateTime(2026, 12, 19, 8),
      medications: const [
        Medication(
            id: 1, name: 'Old med', timesOfDay: [600], daysOfWeek: Medication.everyDay),
      ],
      doses: const [],
    ).encode();

    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async {
        switch (call.method) {
          case 'backupStatus':
            return confirmed
                ? <String, Object?>{'folderName': 'Old folder'}
                : <String, Object?>{};
          case 'googleBackupEnabled':
            return false;
          case 'pickBackupFolder':
            return <String, Object?>{'folderName': 'Old folder'};
          case 'listBackups':
            return [newest, older];
          case 'readBackup':
            final name = (call.arguments as Map)['name'] as String;
            // The newest file is damaged; the older one is a healthy backup.
            return name == newest ? 'this is not json' : healthy;
          case 'confirmBackupFolder':
            confirmed = true;
            return null;
          case 'discardBackupFolder':
            discarded = true;
            return null;
          case 'writeBackup':
            wrote = true;
            return null;
          case 'readPendingActions':
            return <Object?>[];
          case 'readFiredEvents':
            return <Object?>[];
          case 'outstandingDismissedThrough':
            return 0;
          case 'cancelDose':
            return true;
          case 'scheduleDose':
            return true;
          default:
            return null;
        }
      },
    );

    // One medication on the phone, so the keep-path backup has something to write.
    await tester.runAsync(() async {
      await DoseDatabase.instance.upsertMedication(const Medication(
        name: 'Phone med',
        timesOfDay: [540],
        daysOfWeek: Medication.everyDay,
      ));
    });

    await tester.pumpWidget(
        MaterialApp(home: BackupPage(scheduler: DoseScheduler())));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Choose backup folder'));
    // First offer: the damaged newest file. Answer Restore.
    await pumpUntil(tester, find.text('This folder has backups'));
    await tester.tap(find.widgetWithText(FilledButton, 'Restore'));
    // The damaged file is reported by name and skipped, not fatal.
    await pumpUntil(tester, find.textContaining("Couldn't read $newest"));
    // The next-oldest file is offered instead of the pick being aborted: wait
    // until the first dialog has left and exactly one offer remains, then keep.
    await pumpUntilExactlyOne(tester, find.text("Keep this phone's data"));
    // The second offer names the next-oldest backup, not the damaged newest.
    await pumpUntil(tester, find.textContaining('The newest is from 2026-12-19'));
    expect(find.textContaining('The newest is from 2026-12-19'), findsOneWidget);
    expect(find.textContaining('The newest is from 2026-12-20'), findsNothing,
        reason: 'the damaged newest file must not be offered again');
    await tester.tap(find.text("Keep this phone's data"));
    // Keep-and-confirm ran: folder confirmed, today's backup written there.
    await pumpUntil(
        tester, find.textContaining('Backups will be saved to Old folder'));

    expect(confirmed, isTrue, reason: 'the picked folder must be confirmed');
    expect(wrote, isTrue, reason: 'the keep-path backup must be written');
    expect(discarded, isFalse,
        reason: 'a damaged file must not make the flow discard the pending folder');
    expect(tester.takeException(), isNull);
  });

  // The page going idle again (the folder button re-enabled) means the _run
  // finished, including its finally.
  Future<void> pumpUntilIdle(WidgetTester tester, {int maxTurns = 300}) async {
    for (var i = 0; i < maxTurns; i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 50));
      final buttons = tester
          .widgetList<FilledButton>(find.widgetWithText(FilledButton, 'Choose backup folder'));
      if (buttons.isNotEmpty && buttons.first.onPressed != null) return;
    }
    fail('page never went idle');
  }

  testWidgets(
      'when every backup file in the picked folder is unreadable, the pick is '
      'cancelled and the folder is not confirmed (nothing is overwritten)',
      (tester) async {
    var confirmed = false;
    var discarded = false;
    var wrote = false;
    const newest = 'dosekeeper-backup-2026-12-20.json';

    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async {
        switch (call.method) {
          case 'backupStatus':
            return <String, Object?>{};
          case 'googleBackupEnabled':
            return false;
          case 'pickBackupFolder':
            return <String, Object?>{'folderName': 'Old folder'};
          case 'listBackups':
            return [newest];
          case 'readBackup':
            return 'this is not json';
          case 'confirmBackupFolder':
            confirmed = true;
            return null;
          case 'discardBackupFolder':
            discarded = true;
            return null;
          case 'writeBackup':
            wrote = true;
            return null;
          default:
            return null;
        }
      },
    );

    await tester.pumpWidget(
        MaterialApp(home: BackupPage(scheduler: DoseScheduler())));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Choose backup folder'));
    await pumpUntil(tester, find.text('This folder has backups'));
    await tester.tap(find.widgetWithText(FilledButton, 'Restore'));
    // The only file is unreadable: reported by name, and with no readable
    // candidate left the pick now requires an explicit Keep answer.
    await pumpUntil(tester, find.textContaining("Couldn't read $newest"));
    await pumpUntil(tester, find.text('No readable backups'));
    // Answer Cancel: nothing may be confirmed or written into the folder.
    await tester.tap(find.text('Cancel'));
    await pumpUntilIdle(tester);

    expect(discarded, isTrue,
        reason: 'with nothing readable, the pending folder must be discarded');
    expect(confirmed, isFalse,
        reason: 'the folder must not be confirmed, or a backup would land in it');
    expect(wrote, isFalse, reason: 'no backup may be written into the folder');
    expect(find.textContaining('Backups will be saved to'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
