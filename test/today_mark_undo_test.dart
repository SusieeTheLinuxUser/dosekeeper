import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/today_page.dart';

/// Skip sits right next to Taken on every dose tile, and either one cancels the
/// dose's alarm. A mis-tap on an upcoming dose used to turn its alarm off for good:
/// the tile lost its buttons and nothing could bring the dose back, so it never
/// rang. Now the snackbar offers Undo, which puts the dose back to pending and
/// re-arms it.
///
/// Own file: see today_mark_alarm_test.dart for why a TodayPage test that
/// completes a full refresh can't share a process with other such tests.
void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_mark_undo_test')).path);
  });

  testWidgets('Undo after a mis-tapped Skip brings the dose back and re-arms it',
      (tester) async {
    final armed = <int>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async {
        final args = call.arguments is Map ? call.arguments as Map : const {};
        switch (call.method) {
          case 'scheduleDose':
            armed.add(args['doseId'] as int);
            return true;
          case 'cancelDose':
            armed.remove(args['doseId'] as int);
            return null;
        }
        return switch (call.method) {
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
        };
      },
    );
    // A dose later today (or just before midnight if the test runs late), so it
    // is upcoming and armed.
    final now = DateTime.now();
    final minutes = (now.hour * 60 + now.minute + 30).clamp(0, 23 * 60 + 59);
    int? doseId;
    await tester.runAsync(() async {
      final medId = await DoseDatabase.instance.upsertMedication(Medication(
        name: 'Sertraline',
        timesOfDay: [minutes],
        daysOfWeek: Medication.everyDay,
      ));
      doseId = await DoseDatabase.instance
          .ensureDose(medId, DateTime(now.year, now.month, now.day, 0, minutes));
    });
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: TodayPage(scheduler: DoseScheduler()))));
    Future<void> pumpUntil(bool Function() done) async {
      for (var i = 0; i < 400 && !done(); i++) {
        await tester
            .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
    }

    await pumpUntil(() => find.byTooltip('Skip').evaluate().isNotEmpty);
    if (DateTime(now.year, now.month, now.day, 0, minutes).isAfter(DateTime.now())) {
      expect(armed, contains(doseId), reason: 'an upcoming dose is armed');
    }

    await tester.tap(find.byTooltip('Skip'));
    await pumpUntil(() => find.text('Undo').evaluate().isNotEmpty);
    expect(find.text('Undo'), findsOneWidget,
        reason: 'a mark that turns an alarm off must be undoable');
    expect(armed, isNot(contains(doseId)));
    expect(tester.widget<SnackBar>(find.byType(SnackBar)).persist, isFalse,
        reason: 'an action snackbar persists by default and would hide later messages');
    // Let the mark's refresh land (the tile loses its buttons), and the snackbar
    // finish its entrance animation, before tapping its action.
    await pumpUntil(() => find.byTooltip('Skip').evaluate().isEmpty);
    await tester.pump(const Duration(seconds: 1));

    await tester.tap(find.text('Undo'));
    await pumpUntil(() => find.byTooltip('Skip').evaluate().isNotEmpty);
    final stored = await tester.runAsync(() => DoseDatabase.instance.dose(doseId!));
    expect(stored!.status, DoseStatus.pending);
    expect(stored.actionedAt, isNull);
    expect(find.byTooltip('Skip'), findsOneWidget, reason: 'the tile is answerable again');
    if (stored.scheduledAt.isAfter(DateTime.now())) {
      expect(armed, contains(doseId), reason: 'undo must re-arm the alarm');
    }
    await tester.pumpAndSettle(const Duration(seconds: 5)); // drain snackbar timers
  });

  test('undoing a mark never overwrites a newer answer', () async {
    final db = DoseDatabase.instance;
    final medId = await db.upsertMedication(const Medication(
        name: 'Test', timesOfDay: [540], daysOfWeek: Medication.everyDay));
    final id = (await db.ensureDose(medId, DateTime(2030, 1, 1, 9)))!;
    await db.setDoseStatus(id, DoseStatus.taken);
    // The alarm screen's answer landed after the Skip being undone.
    expect(await db.revertDoseToPending(id, from: DoseStatus.skipped), isFalse);
    expect((await db.dose(id))!.status, DoseStatus.taken);
    expect(await db.revertDoseToPending(id, from: DoseStatus.taken), isTrue);
    expect((await db.dose(id))!.status, DoseStatus.pending);
  });
}
