import 'dart:io';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/backup_format.dart';
import 'package:dosekeeper/services/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// The doses the home-screen widget is handed after a sync or an answer. What it makes of them
/// is tested in NextDoseWidgetTest.kt.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final db = DoseDatabase.instance;
  final scheduler = DoseScheduler();
  var sent = <Map<Object?, Object?>>[]; // every updateWidget call
  var pendingActions = <Map<String, Object>>[]; // answers from the alarm screen
  var sentBeforeAck = 0; // how many lists the widget had when the last of those was deleted
  var refuse = <String>{}; // native calls that throw

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(
        (await Directory.systemTemp.createTemp('dosekeeper_home_widget_test')).path);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('dev.susiee.dosekeeper/alarms'), (call) async {
      if (refuse.contains(call.method)) throw PlatformException(code: 'refused');
      switch (call.method) {
        case 'updateWidget':
          sent.add(call.arguments as Map);
        case 'readPendingActions':
          return pendingActions;
        case 'ackPendingAction':
          sentBeforeAck = sent.length;
          pendingActions = [
            for (final a in pendingActions)
              if (a['doseId'] != (call.arguments as Map)['doseId']) a,
          ];
          return true;
        case 'scheduleDose':
          return true;
        case 'readFiredEvents':
          return const <Object>[];
        case 'outstandingDismissedThrough':
          return 0;
      }
      return null;
    });
  });

  setUp(() async {
    sent = [];
    pendingActions = [];
    refuse = {};
    final conn = await db.database;
    await conn.delete('doses');
    await conn.delete('medications');
  });

  DateTime nov(int day, int hour, [int minute = 0]) => DateTime(2026, 11, day, hour, minute);

  Future<Medication> addMed(String name, List<int> hours, {String dosage = ''}) async {
    final med = Medication(
      name: name,
      dosage: dosage,
      timesOfDay: [for (final h in hours) h * 60],
      daysOfWeek: Medication.everyDay,
    );
    return med.copyWith(id: await db.upsertMedication(med));
  }

  /// The last list sent, as "9 8:00 Alphazine, done". Only the days up to [through].
  List<String>? shown({int through = 10}) => (sent.last['doses'] as List?)
      ?.cast<Map<Object?, Object?>>()
      .map((d) => (DateTime.fromMillisecondsSinceEpoch(d['at'] as int), d))
      .where((d) => d.$1.day <= through)
      .map((d) => '${d.$1.day} ${d.$1.hour}:00 ${d.$2['name']}${d.$2['done'] == true ? ', done' : ''}')
      .toList();

  Future<int> doseId(DateTime at) async =>
      (await db.dosesBetween(at, at.add(const Duration(minutes: 1)))).single.id!;

  test('gets today and the coming days', () async {
    await addMed('Alphazine', [8, 20], dosage: '1 pill');
    await scheduler.sync(now: nov(9, 7));

    expect(sent.single['asOf'], nov(9, 7).millisecondsSinceEpoch);
    final doses = (sent.single['doses'] as List).cast<Map<Object?, Object?>>();
    expect(doses.first, {
      'id': await doseId(nov(9, 8)),
      'at': nov(9, 8).millisecondsSinceEpoch,
      'name': 'Alphazine',
      'dosage': '1 pill',
      'done': false,
    });
    expect(shown(), ['9 8:00 Alphazine', '9 20:00 Alphazine', '10 8:00 Alphazine', '10 20:00 Alphazine']);
    // Far enough for a weekly dose to be there too.
    expect(DateTime.fromMillisecondsSinceEpoch(doses.last['at'] as int).day, greaterThan(15));
  });

  test('follows taken, skipped and undone', () async {
    await addMed('Alphazine', [8, 20]);
    await scheduler.sync(now: nov(9, 7));
    final (morning, evening) = (await doseId(nov(9, 8)), await doseId(nov(9, 20)));

    await scheduler.markTaken(morning);
    await scheduler.markSkipped(evening); // ahead of time
    await scheduler.sync(now: nov(9, 9));
    expect(shown(through: 9), ['9 8:00 Alphazine, done', '9 20:00 Alphazine, done']);

    await scheduler.undoMark(evening, DoseStatus.skipped);
    await scheduler.sync(now: nov(9, 9));
    expect(shown(through: 9), ['9 8:00 Alphazine, done', '9 20:00 Alphazine']);

    // A hand-edited database can hold "missed", which is not an answer.
    await (await db.database).update('doses', {'status': 'missed'}, where: 'id = $morning');
    await scheduler.sync(now: nov(9, 9));
    expect(shown(through: 9), ['9 8:00 Alphazine', '9 20:00 Alphazine']);
  });

  test('is told of an answer at once: the app can be gone before the next sync ends', () async {
    await addMed('Alphazine', [12]);
    await scheduler.sync();
    final now = DateTime.now(); // the real clock here, and tomorrow's dose: right at midnight too
    final id = await doseId(DateTime(now.year, now.month, now.day + 1, 12));
    bool done() => (sent.last['doses'] as List)
        .cast<Map<Object?, Object?>>()
        .singleWhere((d) => d['id'] == id)['done'] as bool;
    expect(done(), isFalse);

    await scheduler.markTaken(id);
    refuse = {'cancelDose'}; // the caller still hears that the alarm may ring
    await expectLater(scheduler.silence(id), throwsA(isA<PlatformException>()));
    expect(done(), isTrue);

    await scheduler.undoMark(id, DoseStatus.taken);
    expect(done(), isFalse);

    pendingActions = [
      {'doseId': id, 'action': 'TAKEN', 'at': now.millisecondsSinceEpoch},
    ];
    await scheduler.applyPendingAlarmActions();
    expect(pendingActions, isEmpty, reason: 'the widget cannot read it there any more');
    expect(sentBeforeAck, sent.length, reason: 'so it has to know before');
    expect(done(), isTrue);
  });

  test('has the answers from the alarm screen by the end of that sync', () async {
    await addMed('Alphazine', [8]);
    await addMed('Betamol', [8]);
    await scheduler.sync(now: nov(9, 7));
    final at = nov(9, 8).millisecondsSinceEpoch;
    final ids = [for (final d in await db.dosesBetween(nov(9, 8), nov(9, 9))) d.id!];
    pendingActions = [
      {'doseId': ids[0], 'action': 'TAKEN', 'at': at},
      {'doseId': ids[1], 'action': 'SNOOZE', 'at': at},
    ];
    await scheduler.sync(now: nov(9, 8, 1));
    expect(pendingActions, isEmpty);
    expect(shown(through: 9), unorderedEquals(['9 8:00 Alphazine, done', '9 8:00 Betamol']));
  });

  test('follows an edited medicine, also while Android will not cancel the old alarm', () async {
    final med = await addMed('Alphazine', [8, 20]);
    await scheduler.sync(now: nov(9, 7));

    refuse = {'cancelDose'};
    await db.upsertMedication(med.copyWith(name: 'Alphazine forte', timesOfDay: [8 * 60, 21 * 60]));
    await scheduler.sync(now: nov(9, 7));
    expect(await db.dosesBetween(nov(9, 20), nov(9, 21)), isNotEmpty, reason: 'kept to try again');
    expect(shown(through: 9), ['9 8:00 Alphazine forte', '9 21:00 Alphazine forte']);

    // Due before its time was changed, so it stays: Today lists it, and its alarm rang.
    await db.upsertMedication(med.copyWith(timesOfDay: [10 * 60]));
    await scheduler.sync(now: nov(9, 9));
    expect(shown(through: 9), ['9 8:00 Alphazine', '9 10:00 Alphazine']);
  });

  test('leaves out a paused medicine until it is resumed', () async {
    final med = await addMed('Alphazine', [6, 8, 20]);
    await addMed('Betamol', [9]);
    await scheduler.sync(now: nov(9, 5));
    await scheduler.markTaken(await doseId(nov(9, 6)));

    // 08:00 is due and not answered: its row stays, as history.
    await scheduler.setPaused(med.id!, true, now: nov(9, 9));
    await scheduler.sync(now: nov(9, 9));
    expect(shown(through: 9), ['9 9:00 Betamol']);

    // Due before the pause and never answered: missed, as on Today. Never "all done".
    await scheduler.setPaused(med.id!, false, now: nov(9, 12));
    await scheduler.sync(now: nov(9, 12));
    expect(shown(through: 9), [
      '9 6:00 Alphazine, done',
      '9 8:00 Alphazine',
      '9 9:00 Betamol',
      '9 20:00 Alphazine',
    ]);
  });

  test('leaves out what is not on the schedule any more', () async {
    final med = await addMed('Alphazine', [8, 20]);
    final other = await addMed('Betamol', [8, 20]);
    await scheduler.sync(now: nov(9, 7));
    await scheduler.markTaken(await db
        .dosesBetween(nov(9, 8), nov(9, 9))
        .then((doses) => doses.firstWhere((d) => d.medicationId == med.id).id!));

    await db.deleteMedication(med.id!);
    // Its 08:00 was missed by now: that row stays too.
    await db.upsertMedication(other.copyWith(asNeeded: true, timesOfDay: [], daysOfWeek: {}));
    await scheduler.sync(now: nov(9, 12));
    expect(shown(), isEmpty);
  });

  test('has the restored doses, and only those', () async {
    await addMed('Alphazine', [8]);
    await scheduler.sync(now: nov(9, 7));
    await scheduler.restore(
      Backup(
        exportedAt: nov(8, 12),
        medications: const [
          Medication(id: 1, name: 'Betamol', timesOfDay: [540], daysOfWeek: Medication.everyDay),
        ],
        doses: [
          Dose(medicationId: 1, scheduledAt: nov(9, 9), status: DoseStatus.taken, actionedAt: nov(9, 9)),
        ],
      ),
      now: nov(9, 10),
    );
    expect(shown(), ['9 9:00 Betamol, done', '10 9:00 Betamol']);
  });

  test('keeps the doses of yesterday: after midnight one can still be due, or snoozed', () async {
    await addMed('Alphazine', [12, 23]);
    await scheduler.sync(now: nov(8, 11));
    await scheduler.sync(now: nov(9, 0, 30));
    expect(shown(through: 9),
        ['8 12:00 Alphazine', '8 23:00 Alphazine', '9 12:00 Alphazine', '9 23:00 Alphazine']);
  });

  test('is told after a failed sync step too, and never fails a sync itself', () async {
    await addMed('Alphazine', [8]);
    refuse = {'readPendingActions'};
    await expectLater(scheduler.sync(now: nov(9, 7)), throwsA(isA<PlatformException>()));
    expect(shown(through: 9), ['9 8:00 Alphazine']);

    refuse = {'updateWidget'};
    await scheduler.sync(now: nov(9, 7));
  });

  test('is told when the doses could not be read, instead of keeping the old ones', () async {
    await addMed('Alphazine', [8]);
    final conn = await db.database;
    await conn.execute('ALTER TABLE doses RENAME TO doses_away');
    addTearDown(() => conn.execute('ALTER TABLE doses_away RENAME TO doses'));
    await expectLater(scheduler.sync(now: nov(9, 7)), throwsA(anything));
    expect(shown(), isNull);
  });
}
