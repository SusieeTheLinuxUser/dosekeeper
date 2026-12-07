import 'dart:convert';
import 'dart:io';

import 'package:dosekeeper/data/database.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/backup_format.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// The backup format and PRN: format 2 adds as-needed medications and prnLogs,
/// and a format-1 file (written before PRN existed) must still restore.
void main() {
  group('Backup with PRN data', () {
    final prnMed = Medication(
      id: 9,
      name: 'Pain relief',
      dosage: '200mg',
      timesOfDay: const [],
      daysOfWeek: const {},
      asNeeded: true,
      minGapMinutes: 240,
      maxDosesPer24h: 3,
    );
    final scheduledMed = Medication(
      id: 6,
      name: 'Meds',
      timesOfDay: const [420],
      daysOfWeek: Medication.everyDay,
    );

    Backup sample() => Backup(
          exportedAt: DateTime(2026, 9, 24, 22, 10),
          medications: [scheduledMed, prnMed],
          doses: [
            Dose(
              medicationId: 6,
              scheduledAt: DateTime(2026, 9, 21, 7),
              status: DoseStatus.taken,
              actionedAt: DateTime(2026, 9, 21, 7, 5),
              firedAt: DateTime(2026, 9, 21, 7, 0, 1),
            ),
          ],
          prnLogs: [
            PrnLog(medicationId: 9, takenAt: DateTime(2026, 9, 24, 8, 15)),
            PrnLog(medicationId: 9, takenAt: DateTime(2026, 9, 24, 14, 40)),
          ],
        );

    test('a PRN backup round-trips byte-for-byte, limits and logs included', () {
      final encoded = sample().encode();
      final restored = Backup.decode(encoded);

      expect(restored.encode(), encoded,
          reason: 'decode(encode(x)) must re-encode byte-for-byte');
      expect(restored.prnLogs, hasLength(2));
      expect(
        restored.prnLogs.map((l) => l.takenAt).toList(),
        [
          DateTime(2026, 9, 24, 8, 15),
          DateTime(2026, 9, 24, 14, 40),
        ],
        reason: 'log order is preserved exactly',
      );

      final med = restored.medications.singleWhere((m) => m.id == 9);
      expect(med.asNeeded, isTrue);
      expect(med.minGapMinutes, 240);
      expect(med.maxDosesPer24h, 3);
      expect(med.timesOfDay, isEmpty);
      expect(med.daysOfWeek, isEmpty);
    });

    test('a format-1 backup (no asNeeded, no prnLogs) still decodes', () {
      // Exactly what a pre-PRN app wrote: format 1, no new keys anywhere.
      const oldFile = '''
      {
        "app": "dosekeeper",
        "format": 1,
        "exportedAt": "2026-09-24T22:10:00+02:00",
        "medications": [
          {
            "id": 6,
            "name": "Meds",
            "dosage": "",
            "times": ["07:00"],
            "days": [1, 2, 3, 4, 5, 6, 7],
            "active": true,
            "notes": "",
            "deleted": false
          }
        ],
        "doses": [
          {
            "medicationId": 6,
            "scheduledAt": "2026-09-21T07:00:00+02:00",
            "status": "taken",
            "actionedAt": "2026-09-21T07:05:00+02:00",
            "firedAt": "2026-09-21T07:00:01+02:00"
          }
        ]
      }
      ''';

      final restored = Backup.decode(oldFile);

      expect(restored.medications, hasLength(1));
      expect(restored.medications.single.asNeeded, isFalse,
          reason: 'a pre-PRN medication is a scheduled one');
      expect(restored.medications.single.minGapMinutes, isNull);
      expect(restored.medications.single.maxDosesPer24h, isNull);
      expect(restored.doses, hasLength(1));
      expect(restored.doses.single.status, DoseStatus.taken);
      expect(restored.prnLogs, isEmpty,
          reason: 'a format-1 file simply has no as-needed logs');
    });

    test('a format-1 file with the new keys stripped from its medication still decodes',
        () {
      // Belt and braces: a format-1 file whose medication objects lost the new
      // keys (e.g. hand-edited) must read with defaults, not fail. (A real
      // format-1 file has no PRN meds at all, so the PRN med and prnLogs are
      // removed here to mimic one.)
      final json = jsonDecode(sample().encode()) as Map<String, dynamic>;
      json['format'] = 1;
      final meds = json['medications'] as List<dynamic>;
      meds.removeWhere((m) => m['name'] == 'Pain relief');
      for (final m in meds) {
        (m as Map<String, dynamic>)
          ..remove('asNeeded')
          ..remove('minGapMinutes')
          ..remove('maxPer24h');
      }
      json.remove('prnLogs');

      final restored = Backup.decode(jsonEncode(json));

      expect(restored.medications, hasLength(1));
      expect(restored.medications.single.asNeeded, isFalse);
      expect(restored.medications.single.minGapMinutes, isNull);
      expect(restored.medications.single.maxDosesPer24h, isNull);
      expect(restored.prnLogs, isEmpty);
      expect(restored.doses, hasLength(1));
    });

    test('rejects a prnLog pointing at a medication the file does not contain', () {
      final json = jsonDecode(sample().encode()) as Map<String, dynamic>;
      (json['prnLogs'] as List<dynamic>).first['medicationId'] = 99;
      expect(() => Backup.decode(jsonEncode(json)), throwsFormatException);
    });

    test('rejects an as-needed log with an unparseable time', () {
      final json = jsonDecode(sample().encode()) as Map<String, dynamic>;
      (json['prnLogs'] as List<dynamic>).first['takenAt'] = 'not-a-time';
      expect(() => Backup.decode(jsonEncode(json)), throwsFormatException);
    });

    test('accepts an as-needed medication with empty times and days', () {
      final json = jsonDecode(sample().encode()) as Map<String, dynamic>;
      // The PRN med entry already has "times": [] and "days": [] -- decode must
      // not reject that the way it rejects a scheduled med with no times.
      expect(() => Backup.decode(jsonEncode(json)), returnsNormally);
    });

    test('still rejects a scheduled medication with empty times', () {
      final json = jsonDecode(sample().encode()) as Map<String, dynamic>;
      final meds = json['medications'] as List<dynamic>;
      final scheduled = meds.firstWhere((m) => m['name'] == 'Meds');
      (scheduled as Map<String, dynamic>)['times'] = <dynamic>[];
      expect(() => Backup.decode(jsonEncode(json)), throwsFormatException);
    });

    test('still rejects a scheduled medication with invalid days', () {
      final json = jsonDecode(sample().encode()) as Map<String, dynamic>;
      final meds = json['medications'] as List<dynamic>;
      final scheduled = meds.firstWhere((m) => m['name'] == 'Meds');
      (scheduled as Map<String, dynamic>)['days'] = [0];
      expect(() => Backup.decode(jsonEncode(json)), throwsFormatException);
    });

    test('preserves PRN log milliseconds through a round-trip', () {
      final withMillis = Backup(
        exportedAt: DateTime(2026, 9, 24, 22, 10),
        medications: [prnMed],
        doses: const [],
        prnLogs: [
          PrnLog(medicationId: 9, takenAt: DateTime(2026, 9, 24, 10, 0, 0, 900)),
        ],
      );

      final restored = Backup.decode(withMillis.encode());

      expect(restored.prnLogs.single.takenAt.millisecondsSinceEpoch,
          DateTime(2026, 9, 24, 10, 0, 0, 900).millisecondsSinceEpoch,
          reason: 'epoch milliseconds must survive encode -> decode exactly; '
              'whole-second serialization would shift the log by 900 ms');
      expect(restored.encode(), withMillis.encode());
    });

    test('rejects out-of-range or fractional limits in a backup file', () {
      for (final bad in [-60, 0, 168 * 60 + 1]) {
        final json = jsonDecode(sample().encode()) as Map<String, dynamic>;
        (json['medications'] as List<dynamic>)
            .singleWhere((m) => m['asNeeded'] == true)['minGapMinutes'] = bad;
        expect(() => Backup.decode(jsonEncode(json)), throwsFormatException,
            reason: 'minGapMinutes $bad bypasses the editor validation and must be rejected');
      }
      for (final bad in [2.9, 0, -1, 100]) {
        final json = jsonDecode(sample().encode()) as Map<String, dynamic>;
        (json['medications'] as List<dynamic>)
            .singleWhere((m) => m['asNeeded'] == true)['maxPer24h'] = bad;
        expect(() => Backup.decode(jsonEncode(json)), throwsFormatException,
            reason: 'maxPer24h $bad must be rejected, not silently truncated');
      }
    });

    test('isEmpty counts prnLogs too', () {
      expect(
        Backup(
          exportedAt: DateTime(2026, 9, 24),
          medications: const [],
          doses: const [],
          prnLogs: [
            PrnLog(medicationId: 1, takenAt: DateTime(2026, 9, 24)),
          ],
        ).isEmpty,
        isFalse,
        reason: 'a database holding only an as-needed log is not empty -- a backup '
            'of it must be written, not skipped',
      );
    });
  });

  group('restore (replaceAll) with PRN data', () {
    test('prnLogs are restored and re-pointed at the new medication ids', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      await databaseFactory.setDatabasesPath(
          (await Directory.systemTemp.createTemp('dosekeeper_backup_prn_restore')).path);

      final db = DoseDatabase.instance;
      // Existing on-device data that the restore replaces.
      final oldMedId = await db.upsertMedication(const Medication(
        name: 'Old',
        timesOfDay: [420],
        daysOfWeek: Medication.everyDay,
      ));
      await db.insertPrnLog(oldMedId, DateTime(2026, 9, 20, 9));

      final backup = Backup(
        exportedAt: DateTime(2026, 9, 24, 22, 10),
        medications: [
          Medication(
            id: 42,
            name: 'Pain relief',
            timesOfDay: const [],
            daysOfWeek: const {},
            asNeeded: true,
            minGapMinutes: 240,
            maxDosesPer24h: 3,
          ),
          Medication(
            id: 43,
            name: 'Meds',
            timesOfDay: const [420],
            daysOfWeek: Medication.everyDay,
          ),
        ],
        doses: [
          Dose(
            medicationId: 43,
            scheduledAt: DateTime(2026, 9, 21, 7),
            status: DoseStatus.taken,
            actionedAt: DateTime(2026, 9, 21, 7, 5),
          ),
        ],
        prnLogs: [
          PrnLog(medicationId: 42, takenAt: DateTime(2026, 9, 24, 8, 15)),
          PrnLog(medicationId: 42, takenAt: DateTime(2026, 9, 23, 21, 0)),
        ],
      );

      await db.replaceAll(backup.medications, backup.doses, backup.prnLogs);

      final meds = await db.medications(includeDeleted: true);
      expect(meds, hasLength(2));
      final prn = meds.singleWhere((m) => m.name == 'Pain relief');
      expect(prn.asNeeded, isTrue);
      expect(prn.minGapMinutes, 240);
      expect(prn.maxDosesPer24h, 3);
      expect(prn.id, isNot(42), reason: 'restore assigns fresh ids');

      // The old PRN log is gone; the restored ones point at the NEW med id.
      final logs = await db.allPrnLogs();
      expect(logs, hasLength(2));
      expect(logs.every((l) => l.medicationId == prn.id), isTrue);
      expect(logs.map((l) => l.takenAt).toList(), [
        DateTime(2026, 9, 24, 8, 15),
        DateTime(2026, 9, 23, 21, 0),
      ]);

      final doses = await db.allDoses();
      expect(doses, hasLength(1));
      expect(doses.single.medicationId, meds.singleWhere((m) => m.name == 'Meds').id);
      expect(doses.single.status, DoseStatus.taken);
    });
  });
}
