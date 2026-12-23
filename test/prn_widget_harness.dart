/// Shared harness for the Today-page PRN widget tests. Each PRN scenario lives
/// in its own *_test.dart file on purpose: a TodayPage test that completes a full
/// refresh can only share a process with tests that never do one (the
/// BackupService singleton's serial-run guard is rooted in the zone of the first
/// such test -- see the comment above widget_test.dart's screen-reader group and
/// test/today_load_test.dart), and every PRN scenario pumps a full refresh.
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:dosekeeper/ui/today_page.dart';

final prnDb = DoseDatabase.instance;

/// Dose ids whose cancelDose calls throw, to simulate a refused platform cancel.
final failCancelIds = <int>{};

/// Dose ids the faked alarm layer has armed right now, and those it was told to cancel.
final armedIds = <int>{};
final cancelledIds = <int>{};

/// The names of all calls to the platform, in order.
final platformCalls = <String>[];

/// Answers from the alarm screen the app hasn't stored yet, as the platform sends them.
final pendingActions = <Map<String, Object>>[];

/// Rings the app hasn't stored yet, as the platform sends them.
final firedEvents = <Map<String, Object>>[];

/// What becomes of the file handed to Android's save dialog (its name and bytes): true once it
/// is written, null if the user backs out.
Future<bool?> Function(Map<Object?, Object?> file) onSaveCsv = (_) async => null;

Object? _alarmCall(String method, int id) {
  if (method == 'scheduleDose') {
    armedIds.add(id);
    return true;
  }
  if (failCancelIds.contains(id)) throw PlatformException(code: 'cancel_failed');
  armedIds.remove(id);
  cancelledIds.add(id);
  return null;
}

Future<void> prnHarnessSetUpAll(String tag) async {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  await databaseFactory.setDatabasesPath(
      (await Directory.systemTemp.createTemp('dosekeeper_$tag')).path);
  // Everything refresh() touches outside the database is faked, as in
  // today_load_test.dart.
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
    const MethodChannel('dev.susiee.dosekeeper/alarms'),
    (call) async {
      platformCalls.add(call.method);
      return switch (call.method) {
        'scheduleDose' ||
        'cancelDose' =>
          _alarmCall(call.method, (call.arguments as Map)['doseId'] as int),
        'readPendingActions' => [...pendingActions],
        'readFiredEvents' => [...firedEvents],
        'saveCsv' => await onSaveCsv(call.arguments as Map),
        'csvSeparator' => ';', // as in Poland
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
}

Future<void> prnHarnessSetUp() async {
  failCancelIds.clear();
  armedIds.clear();
  cancelledIds.clear();
  pendingActions.clear();
  firedEvents.clear();
  final conn = await prnDb.database;
  await conn.delete('prn_logs');
  await conn.delete('doses');
  await conn.delete('medications');
}

/// tester.runAsync returns a nullable future (null for void callbacks and for a
/// callback that threw, which the framework reports itself); the database calls
/// here return real values, so a plain cast is enough.
Future<T> prnRun<T>(WidgetTester tester, Future<T> Function() f) async =>
    await tester.runAsync(f) as T;

/// Pumps the real TodayPage (in a Scaffold, like HomeShell gives it) or [page], and
/// waits for [finder] to appear, alternating real async turns with fake-clock pumps.
Future<void> pumpTodayUntil(
  WidgetTester tester,
  Finder finder, {
  int maxTurns = 400,
  TodayPage? page,
}) async {
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(body: page ?? TodayPage(scheduler: DoseScheduler())),
  ));
  for (var i = 0; i < maxTurns && finder.evaluate().isEmpty; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
  }
  expect(finder.evaluate(), isNotEmpty,
      reason: 'expected the finder to match something');
}

Future<int> addPrnMed({int? minGapMinutes, int? maxPer24h}) =>
    prnDb.upsertMedication(Medication(
      name: 'Pain relief',
      dosage: '200mg',
      timesOfDay: const [],
      daysOfWeek: const {},
      asNeeded: true,
      minGapMinutes: minGapMinutes,
      maxDosesPer24h: maxPer24h,
    ));
