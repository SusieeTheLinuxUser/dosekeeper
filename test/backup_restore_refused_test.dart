import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/backup_format.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/backup_page.dart';

/// A restore whose alarms Android refuses (per-dose PlatformException, e.g. the
/// per-app alarm limit) must say so in its toast instead of claiming "Alarms
/// re-armed": restore() continues past each refused alarm so the rest still arm, and
/// the count is in DoseScheduler.unarmedAlarms.
///
/// Own file on purpose: BackupService's serial-run guard is rooted in the zone of the
/// first widget test that touches it, so a test whose restore completes a full
/// backUpQuietly can only share a process with tests that never do.
void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    // Temp databases path, so nothing touches a real one (same as rearm_test).
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_restore_refused_test'))
            .path);
  });

  testWidgets(
      'a restore whose alarms Android refuses says so instead of claiming re-armed',
      (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async => switch (call.method) {
            'backupStatus' => <String, Object?>{},
            'googleBackupEnabled' => false,
            'pickBackupFile' => Backup(
                exportedAt: DateTime(2026, 11, 29, 8),
                medications: const [
                  Medication(
                      id: 1,
                      name: 'Restored',
                      timesOfDay: [600],
                      daysOfWeek: Medication.everyDay),
                ],
                doses: const [],
              ).encode(),
            'readPendingActions' => <Object?>[],
            'readFiredEvents' => <Object?>[],
            'outstandingDismissedThrough' => 0,
            'cancelDose' => true,
            // Every alarm refused, as at Android's per-app alarm limit.
            'scheduleDose' => throw PlatformException(code: 'refused'),
            _ => null,
          },
    );
    await tester.pumpWidget(
        MaterialApp(home: BackupPage(scheduler: DoseScheduler())));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Restore from a backup file'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Restore'));
    // pump() without a duration keeps the snackbar's dismiss timer from firing.
    for (var i = 0;
        i < 1200 && find.textContaining('Android refused').evaluate().isEmpty;
        i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 100)); // build the snackbar frame

    expect(find.textContaining('Android refused'), findsOneWidget,
        reason: 'the toast must say the alarms were not all re-armed');
    expect(find.textContaining('Alarms re-armed'), findsNothing,
        reason: 'the full success message must not show when alarms were refused');
    expect(tester.takeException(), isNull);
  });
}
