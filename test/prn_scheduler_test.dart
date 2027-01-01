import 'dart:io';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/backup_format.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// An as-needed (PRN) medication must never become scheduled doses or alarms:
/// nothing about it can be missed, so it must never enter the missed-dose path
/// either. Runs sync() against a real SQLite database with the native alarm
/// channel faked, recording what would be armed/cancelled (same shape as
/// rearm_test.dart).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  var armed = <int, int>{}; // doseId -> triggerAt millis
  var cancelled = <int>[];
  var scheduleCalls = 0;
  var pendingActions = <Map<String, dynamic>>[];
  var drainCalls = 0;
  // doseId -> at millis: when cancelDose runs for that dose, the native side
  // commits a Taken answer mid-cancel (visible only to the NEXT drain).
  var takenOnCancel = <int, int>{};

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_prn_scheduler_test')).path);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dev.susiee.dosekeeper/alarms'),
      (call) async {
        final args = call.arguments is Map
            ? Map<Object?, Object?>.from(call.arguments as Map)
            : const {};
        switch (call.method) {
          case 'scheduleDose':
            scheduleCalls++;
            armed[args['doseId'] as int] = (args['triggerAt'] as num).toInt();
            return true;
          case 'cancelDose':
            final id = args['doseId'] as int;
            armed.remove(id);
            cancelled.add(id);
            final at = takenOnCancel[id];
            if (at != null) {
              pendingActions.add(
                  {'doseId': id, 'action': 'TAKEN', 'at': at});
            }
            return null;
          case 'readPendingActions':
            drainCalls++;
            // The first drain (top of sync) sees nothing; answers staged after
            // it become visible to the reconcile drain.
            return drainCalls == 1 ? <Object?>[] : pendingActions;
          case 'readFiredEvents':
            return <Object?>[];
          case 'outstandingDismissedThrough':
            return 0;
          default:
            return null;
        }
      },
    );
  });

  setUp(() async {
    armed = {};
    cancelled = [];
    scheduleCalls = 0;
    pendingActions = [];
    drainCalls = 0;
    takenOnCancel = {};
    // DoseDatabase is a singleton; isolate tests by clearing its rows.
    final conn = await DoseDatabase.instance.database;
    await conn.delete('prn_logs');
    await conn.delete('doses');
    await conn.delete('medications');
  });

  final db = DoseDatabase.instance;
  final scheduler = DoseScheduler();
  // A Monday, so "today 09:00" is in the future whatever the wall clock is.
  final monday = DateTime(2026, 11, 2, 10, 0);

  test('an as-needed medication is never materialised as doses or armed', () async {
    await db.upsertMedication(const Medication(
      name: 'Pain relief',
      timesOfDay: [540], // even if a hand-edited row still lists times ...
      daysOfWeek: Medication.everyDay,
      asNeeded: true,
    ));
    await scheduler.sync(now: monday);

    final doses = await db.allDoses();
    expect(doses, isEmpty,
        reason: 'a PRN medication has no schedule, so no dose rows at all');
    expect(scheduleCalls, 0, reason: 'a PRN dose is never armed as an alarm');
    expect(armed, isEmpty);
    // And the missed-dose path has nothing to notify about: no pending doses
    // before now exist for it at all.
    expect(await db.pendingDosesBefore(monday.add(const Duration(days: 4))), isEmpty);
  });

  test('switching to as-needed stops future doses but never deletes past history',
      () async {
    final medId = await db.upsertMedication(const Medication(
      name: 'Was scheduled',
      timesOfDay: [540],
      daysOfWeek: Medication.everyDay,
    ));
    await scheduler.sync(now: monday);
    final before = await db.upcomingPendingDoses(monday, monday.add(DoseScheduler.horizon));
    expect(before, isNotEmpty, reason: 'scheduled med must have pending doses first');
    expect(armed, isNotEmpty);
    // A dose 3 days in the past, still pending: a real MISSED dose, i.e. history.
    final missedId = (await db.ensureDose(
        medId, DateTime(2026, 10, 30, 9, 0)))!;
    // A dose 90m in the past: inside the 2h grace, not missed yet. (08:30, so it
    // doesn't collide with the materialised 09:00 slot.)
    final graceId = (await db.ensureDose(
        medId, monday.subtract(const Duration(minutes: 90))))!;
    // A future dose beyond the horizon window (materialised for a later day).
    final beyondId = (await db.ensureDose(
        medId, monday.add(const Duration(days: 30))))!;
    // Today's 09:00 was taken an hour ago.
    final takenId = (await db.dosesBetween(DateTime(2026, 11, 2, 9), monday)).single.id!;
    await db.setDoseStatus(takenId, DoseStatus.taken);
    armed.remove(takenId);

    // Now edit it to as-needed (the editor clears times/days) and sync again.
    final med = (await db.medications()).single;
    await db.upsertMedication(med.copyWith(
      asNeeded: true,
      timesOfDay: const [],
      daysOfWeek: const {},
    ));
    await scheduler.sync(now: monday);

    expect(await db.upcomingPendingDoses(monday, monday.add(DoseScheduler.horizon)),
        isEmpty,
        reason: 'future pending doses of a now-as-needed med are orphans and must be deleted');
    expect(await db.dose(beyondId), isNull,
        reason: 'a future pending dose beyond the horizon window must be reconciled too');
    expect(await db.dose(graceId), isNull,
        reason: 'a dose still inside the 2h grace is not history yet and is reconciled away');
    final missed = await db.dose(missedId);
    expect(missed, isNotNull,
        reason: 'a past MISSED dose is history: switching to PRN must NEVER delete it '
            '(the adherence grid depends on it)');
    expect(missed!.status, DoseStatus.pending,
        reason: 'the missed row stays exactly as it was -- missed stays missed');
    expect(cancelled, containsAll([...before.map((d) => d.id), graceId, beyondId]),
        reason: 'future/in-grace alarms must be cancelled');
    expect(armed, isEmpty);
    final remaining = await db.pendingDosesBefore(DateTime(2027));
    expect(remaining.where((d) => d.medicationId == medId).map((d) => d.id), [missedId],
        reason: 'only the already-missed history row remains pending for the PRN med');
  });

  test('a scheduled medication next to a PRN one still gets its doses and alarms',
      () async {
    await db.upsertMedication(Medication(
      name: 'Scheduled',
      timesOfDay: const [540],
      daysOfWeek: Medication.everyDay,
    ));
    await db.upsertMedication(Medication(
      name: 'PRN',
      timesOfDay: [],
      daysOfWeek: {},
      asNeeded: true,
      minGapMinutes: 240,
      maxDosesPer24h: 3,
    ));
    await scheduler.sync(now: monday);

    final doses = await db.allDoses();
    expect(doses, isNotEmpty);
    final meds = {for (final m in await db.medications()) m.id: m};
    expect(doses.every((d) => meds[d.medicationId]?.asNeeded != true), isTrue,
        reason: 'only the scheduled medication has dose rows');
    // Every dose still in the future is armed, and today's 09:00 too (an hour
    // past at the fake now of 10:00 and never rang, so it is armed late).
    expect(
      scheduleCalls,
      doses.where((d) => !d.scheduledAt.isBefore(monday.subtract(Dose.missedAfter))).length,
    );
  });

  test('an alarm answer arriving during conversion cleanup is applied, not deleted',
      () async {
    final medId = await db.upsertMedication(const Medication(
      name: 'Was scheduled',
      timesOfDay: [540],
      daysOfWeek: Medication.everyDay,
    ));
    await scheduler.sync(now: monday);
    final overdueId = (await db.ensureDose(
        medId, monday.subtract(const Duration(minutes: 90))))!; // inside the 2h grace

    // The user taps Taken on the alarm screen AFTER the top-of-sync drain but
    // BEFORE the reconcile drain: the answer must land and the row must survive.
    pendingActions = [
      {'doseId': overdueId, 'action': 'TAKEN', 'at': monday.millisecondsSinceEpoch},
    ];
    final med = (await db.medications()).single;
    await db.upsertMedication(med.copyWith(
      asNeeded: true,
      timesOfDay: const [],
      daysOfWeek: const {},
    ));
    // Reset so the conversion sync's FIRST drain (top of sync) sees nothing and
    // only the reconcile drain receives the staged answer.
    drainCalls = 0;
    await scheduler.sync(now: monday);

    final d = await db.dose(overdueId);
    expect(d, isNotNull,
        reason: 'an answered dose is history and must not be deleted by the '
            'conversion cleanup, even if the answer arrived mid-sync');
    expect(d!.status, DoseStatus.taken);
  });

  test('a Taken committed during the cancel is drained before the row is deleted',
      () async {
    final medId = await db.upsertMedication(const Medication(
      name: 'Was scheduled',
      timesOfDay: [540],
      daysOfWeek: Medication.everyDay,
    ));
    await scheduler.sync(now: monday);
    final overdueId = (await db.ensureDose(
        medId, monday.subtract(const Duration(minutes: 90))))!; // inside the 2h grace
    final med = (await db.medications()).single;
    await db.upsertMedication(med.copyWith(
      asNeeded: true,
      timesOfDay: const [],
      daysOfWeek: const {},
    ));
    // The alarm screen commits Taken WHILE the cancel for this dose is in
    // flight: after the top-of-sync drain, visible only to the drain that runs
    // after all cancels. The row must survive as taken, not be deleted.
    takenOnCancel[overdueId] = monday.millisecondsSinceEpoch;
    drainCalls = 0;
    await scheduler.sync(now: monday);

    expect(cancelled, contains(overdueId));
    final d = await db.dose(overdueId);
    expect(d, isNotNull,
        reason: 'an answer committed before the cancel must be drained and '
            'stored; deleting the still-pending row would lose it forever');
    expect(d!.status, DoseStatus.taken);
  });

  test('a PRN row that became missed during a sync stall is kept as history',
      () async {
    final medId = await db.upsertMedication(const Medication(
      name: 'Was scheduled',
      timesOfDay: [540],
      daysOfWeek: Medication.everyDay,
    ));
    // A dose 30 min in the FUTURE at sync start, so the selection queries pick it
    // up as an upcoming/PRN-future row, not via the overdue query.
    final futureId = (await db.ensureDose(
        medId, monday.add(const Duration(minutes: 30))))!;
    final med = (await db.medications()).single;
    await db.upsertMedication(med.copyWith(
      asNeeded: true,
      timesOfDay: const [],
      daysOfWeek: const {},
    ));
    // The sync stalls ~3h: at the classify clock the dose is past its 2h grace,
    // i.e. a real missed dose. It must survive as history, not be deleted.
    final classifyAt = monday.add(const Duration(hours: 3));
    await scheduler.sync(now: monday, classifyAt: classifyAt);

    final d = await db.dose(futureId);
    expect(d, isNotNull,
        reason: 'a row already missed at the classify clock must not be deleted, '
            'even when it was selected as a future row at sync start');
    expect(d!.effectiveStatus(classifyAt), DoseStatus.missed);
  });

  test('deleteDoseIfPending only deletes still-pending rows', () async {
    final medId = await db.upsertMedication(const Medication(
      name: 'Test med',
      timesOfDay: [540],
      daysOfWeek: Medication.everyDay,
    ));
    final pendingId =
        (await db.ensureDose(medId, monday.add(const Duration(hours: 1))))!;
    expect(await db.deleteDoseIfPending(pendingId, monday), 0);
    expect(await db.deleteDoseIfPending(pendingId, monday.add(const Duration(hours: 1))), 1);
    expect(await db.dose(pendingId), isNull);

    final takenId =
        (await db.ensureDose(medId, monday.add(const Duration(hours: 2))))!;
    await db.setDoseStatus(takenId, DoseStatus.taken);
    expect(await db.deleteDoseIfPending(takenId, monday.add(const Duration(hours: 2))), 0,
        reason: 'a dose actioned after selection must survive the atomic delete');
    expect((await db.dose(takenId))!.status, DoseStatus.taken);
  });

  test('usage follows corrections and counts each dose of this medicine once', () async {
    const med = Medication(name: 'Test med', timesOfDay: [], daysOfWeek: {}, asNeeded: true);
    final id = await db.upsertMedication(med);
    final other = await db.upsertMedication(med);
    Future<List<DateTime>> times() async => (await db.prnUsage(med.copyWith(id: id), monday)).times;
    final at = monday.subtract(const Duration(hours: 1));
    final taken = (await db.ensureDose(id, monday.subtract(const Duration(days: 2))))!;
    final skipped = (await db.ensureDose(id, monday.subtract(const Duration(hours: 5))))!;
    await db.ensureDose(id, monday.subtract(const Duration(hours: 4))); // missed
    await db.setDoseStatus(taken, DoseStatus.taken, at: at);
    await db.setDoseStatus(skipped, DoseStatus.skipped, at: at);
    await db.setDoseStatus((await db.ensureDose(other, monday))!, DoseStatus.taken, at: at);
    await db.insertPrnLog(other, at);
    final log = await db.insertPrnLog(id, at);
    expect(await times(), [at, at]); // separate doses, same millisecond
    await db.deletePrnLog(log);
    expect(await times(), [at]);
    await db.revertDoseToPending(taken, from: DoseStatus.taken);
    expect(await times(), isEmpty);
    await db.setDoseStatus(skipped, DoseStatus.taken, at: monday);
    expect(await times(), [monday]);
  });

  test('an imported Taken without a mark time needs a full day beyond both windows', () async {
    final backup = Backup.decode('''
      {
        "app": "dosekeeper", "format": 1, "exportedAt": "2026-11-02T10:00:00+01:00",
        "medications": [{"id": 1, "name": "Test med", "times": ["08:00"], "days": [1]}],
        "doses": [{"medicationId": 1, "scheduledAt": "2026-10-26T08:00:00+01:00", "status": "taken"}]
      }
    ''');
    await db.replaceAll(backup.medications, backup.doses, backup.prnLogs);
    final dose = (await db.allDoses()).single;
    expect(dose.actionedAt, isNull);
    final med = (await db.medications()).single.copyWith(asNeeded: true, timesOfDay: [], daysOfWeek: {});
    for (final (gap, hours) in [(null, 48), (240, 48), (72 * 60, 96)]) {
      final current = med.copyWith(minGapMinutes: gap);
      final boundary = dose.scheduledAt.add(Duration(hours: hours));
      await expectLater(db.prnUsage(current, boundary), throwsFormatException);
      final usage = await db.prnUsage(current, boundary.add(const Duration(milliseconds: 1)));
      expect(usage.hasUntimedDose, isTrue);
      expect(usage.times, isEmpty);
    }
  });

  test('logAsNeeded stores the exact time and undoPrnLog removes it', () async {
    final prnId = await db.upsertMedication(const Medication(
      name: 'Pain relief',
      timesOfDay: [],
      daysOfWeek: {},
      asNeeded: true,
    ));
    final at = DateTime(2026, 11, 2, 15, 42, 11);
    final logId = await scheduler.logAsNeeded(prnId, at: at);

    var logs = await db.prnLogsForMedication(prnId);
    expect(logs, hasLength(1));
    expect(logs.single.id, logId);
    expect(logs.single.takenAt, at,
        reason: 'the exact time must be stored, not rounded to a slot');

    // The windowed log query sees it too.
    final inWindow = await db.prnLogsForMedication(
        prnId, since: at.subtract(const Duration(hours: 24)));
    expect(inWindow, hasLength(1));
    final older = await db.prnLogsForMedication(
        prnId, since: at.add(const Duration(hours: 1)));
    expect(older, isEmpty);

    await scheduler.undoPrnLog(logId);
    logs = await db.prnLogsForMedication(prnId);
    expect(logs, isEmpty);
  });
}
