import 'dart:async';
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

/// Backup-page actions that fail outside the two exception types _run knew
/// about must still say so. Before the fixes:
/// - the Google-backup switch's own await was unguarded entirely;
/// - a restore whose SQLite write dies (a sqflite error, not a
///   PlatformException) escaped _run unhandled -- no toast, and the page sat
///   there as if the tap had been lost, exactly when the user is deciding
///   whether their data was replaced.
void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    // Temp databases path, so nothing touches a real one (same as rearm_test).
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_backup_fail_test'))
            .path);
  });

  Future<void> waitUntil(WidgetTester tester, Finder finder) async {
    for (var i = 0; i < 400 && finder.evaluate().isEmpty; i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await tester.pumpAndSettle();
  }

  testWidgets(
      'a Google-backup switch whose save fails says so and keeps the old value',
      (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async {
        if (call.method == 'backupStatus') return <String, Object?>{};
        if (call.method == 'googleBackupEnabled') return false;
        if (call.method == 'setGoogleBackupEnabled') {
          throw PlatformException(code: 'simulated', message: 'boom');
        }
        return null;
      },
    );
    await tester.pumpWidget(
        MaterialApp(home: BackupPage(scheduler: DoseScheduler())));
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        isFalse, reason: 'precondition: the switch starts off');

    await tester.tap(find.byType(SwitchListTile));
    await waitUntil(tester, find.text('Failed. Try again.'));

    expect(find.text('Failed. Try again.'), findsOneWidget,
        reason: 'a failed save must say so instead of looking saved');
    expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        isFalse,
        reason: 'the switch keeps its stored value: nothing was saved');
    expect(tester.takeException(), isNull,
        reason: 'the failed save must not escape as an unhandled error');
  });

  testWidgets(
      'a restore whose database write dies says so and keeps the page usable',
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
            _ => null,
          },
    );
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    unawaited(tester.state<NavigatorState>(find.byType(Navigator)).push(
        MaterialPageRoute<void>(builder: (_) => BackupPage(scheduler: DoseScheduler()))));
    await tester.pumpAndSettle();

    // A real sqflite failure for the restore's one write: the medications
    // table is gone (corruption, a botched migration), so replaceAll's
    // transaction dies -- a sqflite error, not a PlatformException.
    await tester.runAsync(
        () async => (await DoseDatabase.instance.database).execute('DROP TABLE medications'));

    await tester.tap(find.text('Restore from a backup file'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Restore'));
    await tester.pumpAndSettle();
    // The database only gets to work in waitUntil, so the restore is still running here.
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(BackupPage), findsOneWidget,
        reason: 'closing the app in the middle of a restore would lock the database');
    await waitUntil(tester, find.text('Failed. Try again.'));

    expect(find.text('Failed. Try again.'), findsOneWidget,
        reason: 'a failed restore must say so instead of looking idle');
    expect(find.textContaining('Restored 1 medication'), findsNothing,
        reason: 'nothing was restored, so the success toast must not show');
    final button = tester.widget<OutlinedButton>(find.widgetWithText(
        OutlinedButton, 'Restore from a backup file'));
    expect(button.onPressed, isNotNull,
        reason: 'the failure must not leave the page stuck busy');
    expect(tester.takeException(), isNull,
        reason: 'the failed restore must not escape as an unhandled error');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(BackupPage), findsNothing, reason: 'and Back works again');
  });
}
