import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:dosekeeper/models/medication.dart';
import 'package:dosekeeper/services/backup_format.dart';
import 'package:dosekeeper/services/backup_service.dart';

void main() {
  final morning = DateTime(2026, 9, 21, 7);

  Backup sample() => Backup(
        exportedAt: DateTime(2026, 9, 24, 22, 10),
        medications: const [
          Medication(
            id: 6,
            name: 'Meds',
            dosage: '1 tablet',
            timesOfDay: [420], // 07:00
            daysOfWeek: Medication.everyDay,
            notes: 'with food',
          ),
          Medication(
            id: 7,
            name: 'Evening',
            timesOfDay: [1290], // 21:30
            daysOfWeek: {1, 3, 5},
            active: false,
          ),
        ],
        doses: [
          Dose(
            medicationId: 6,
            scheduledAt: morning,
            status: DoseStatus.taken,
            actionedAt: DateTime(2026, 9, 21, 19, 19),
            firedAt: morning,
          ),
          Dose(medicationId: 7, scheduledAt: DateTime(2026, 9, 21, 21, 30)),
        ],
      );

  /// Re-encodes [sample] after [edit] changes its raw JSON, for testing rejection.
  String tampered(void Function(Map<String, dynamic> json) edit) {
    final json = jsonDecode(sample().encode()) as Map<String, dynamic>;
    edit(json);
    return jsonEncode(json);
  }

  group('Backup', () {
    test('survives an encode/decode round-trip -- everything a restore needs', () {
      final restored = Backup.decode(sample().encode());

      expect(restored.exportedAt, DateTime(2026, 9, 24, 22, 10));
      expect(restored.medications, hasLength(2));
      final meds = restored.medications.first;
      expect(meds.id, 6);
      expect(meds.name, 'Meds');
      expect(meds.dosage, '1 tablet');
      expect(meds.timesOfDay, [420]);
      expect(meds.daysOfWeek, Medication.everyDay);
      expect(meds.notes, 'with food');
      expect(restored.medications.last.daysOfWeek, {1, 3, 5});
      expect(restored.medications.last.active, isFalse);

      final dose = restored.doses.first;
      expect(dose.medicationId, 6);
      expect(dose.scheduledAt, morning);
      expect(dose.status, DoseStatus.taken);
      expect(dose.actionedAt, DateTime(2026, 9, 21, 19, 19));
      expect(dose.firedAt, morning);
      expect(restored.doses.last.status, DoseStatus.pending);
      expect(restored.doses.last.actionedAt, isNull);
      expect(restored.doses.last.firedAt, isNull);
    });

    test('writes times as readable HH:mm and timestamps with their UTC offset', () {
      final json = jsonDecode(sample().encode()) as Map<String, dynamic>;

      expect((json['medications'] as List).first['times'], ['07:00']);
      expect(
        (json['doses'] as List).first['scheduledAt'] as String,
        matches(RegExp(r'^2026-09-21T07:00:00[+-]\d{2}:\d{2}$')),
      );
    });

    test('reads a timestamp from another timezone as the same instant', () {
      final t = Backup.parseTimestamp('2026-09-21T07:00:00+02:00');

      expect(t.isAtSameMomentAs(DateTime.utc(2026, 9, 21, 5)), isTrue);
    });

    test('rejects a file that is not JSON', () {
      expect(() => Backup.decode('hello'), throwsFormatException);
    });

    test('rejects a top-level JSON array', () {
      expect(() => Backup.decode('[1, 2]'), throwsFormatException);
    });

    test('an export round-trips through a restore without changing anything', () {
      final first = sample().encode();

      final restored = Backup.decode(first);

      expect(restored.encode(), first,
          reason: 'decode(encode(x)) must re-encode byte-for-byte');
    });

    test('reads a half-hour offset as the same instant, both ways', () {
      final t = Backup.parseTimestamp('2026-09-21T07:00:00+05:30');
      expect(t.isAtSameMomentAs(DateTime.utc(2026, 9, 21, 1, 30)), isTrue);

      final restored = Backup.decode(Backup(
        exportedAt: t,
        medications: const [],
        doses: const [],
      ).encode());
      expect(restored.exportedAt.isAtSameMomentAs(t), isTrue,
          reason: 'a +05:30 offset must survive encode -> decode');
    });

    test('reads a UTC (Z) timestamp as the same instant', () {
      final t = Backup.parseTimestamp('2026-09-21T07:00:00Z');

      expect(t.isAtSameMomentAs(DateTime.utc(2026, 9, 21, 7)), isTrue);
    });

    test('rejects two medications sharing an id', () {
      expect(
        () => Backup.decode(tampered((j) {
          final meds = j['medications'] as List<dynamic>;
          // Append a copy so every dose still points at a real medication:
          // only the duplicate-id check can reject this file.
          meds.add(Map<String, dynamic>.from(meds[0] as Map<String, dynamic>));
        })),
        throwsFormatException,
      );
    });

    test('rejects weekdays 0 and 8', () {
      for (final bad in [0, 8]) {
        expect(
          () => Backup.decode(tampered(
              (j) => (j['medications'] as List).first['days'] = [bad])),
          throwsFormatException,
        );
      }
    });

    test('rejects a dose with an unparseable timestamp', () {
      expect(
        () => Backup.decode(tampered(
            (j) => (j['doses'] as List).first['scheduledAt'] = 'not-a-time')),
        throwsFormatException,
      );
    });

    test('rejects an out-of-range timestamp as damaged, not a raw RangeError', () {
      // DateTime.tryParse returns null for unparseable strings but THROWS
      // RangeError for out-of-range values (a hand-edited file can hold a
      // "+275761-..." year). decode() promises a FormatException for anything
      // damaged, so that case must not leak to callers as a raw RangeError.
      final bad = tampered((j) => j['exportedAt'] = '+275761-01-01T00:00:00.000Z');
      expect(() => Backup.decode(bad), throwsFormatException);
      expect(
        () => Backup.decode(tampered((j) =>
            (j['doses'] as List).first['scheduledAt'] = '+300000-01-01T00:00:00.000Z')),
        throwsFormatException,
      );
      try {
        Backup.decode(bad);
        fail('decode should have thrown');
      } on FormatException catch (e) {
        expect(e.message, contains('damaged'),
            reason: 'the caller must get the user-facing damaged message');
      }
    });

    test('rejects boundary times 24:00 and 09:60', () {
      expect(
        () => Backup.decode(
            tampered((j) => (j['medications'] as List).first['times'] = ['24:00'])),
        throwsFormatException,
      );
      expect(
        () => Backup.decode(
            tampered((j) => (j['medications'] as List).first['times'] = ['09:60'])),
        throwsFormatException,
      );
    });

    test('rejects JSON that is not a DoseKeeper backup', () {
      expect(() => Backup.decode('{"app": "something-else"}'), throwsFormatException);
    });

    test('rejects a backup from a newer format it cannot understand', () {
      expect(
        () => Backup.decode(tampered((j) => j['format'] = Backup.formatVersion + 1)),
        throwsFormatException,
      );
    });

    test('rejects format 0 and negative formats, not just newer ones', () {
      for (final bad in [0, -1]) {
        expect(
          () => Backup.decode(tampered((j) => j['format'] = bad)),
          throwsFormatException,
          reason: 'format $bad must be rejected, not restored as if current',
        );
      }
    });

    test('rejects a dose pointing at a medication the file does not contain', () {
      expect(
        () => Backup.decode(tampered((j) => (j['doses'] as List).first['medicationId'] = 99)),
        throwsFormatException,
      );
    });

    test('rejects two doses sharing a medication and time', () {
      // replaceAll inserts with ConflictAlgorithm.ignore, so a duplicate slot would
      // restore silently short -- fewer dose records than the file claims, no error.
      expect(
        () => Backup.decode(tampered((j) {
          final doses = j['doses'] as List<dynamic>;
          doses.add(Map<String, dynamic>.from(doses.first as Map<String, dynamic>));
        })),
        throwsFormatException,
      );
      // Same medication, a different time is fine; the same time under another
      // medication is fine too.
      final ok = Backup.decode(tampered((j) {
        final doses = j['doses'] as List<dynamic>;
        final copy = Map<String, dynamic>.from(doses.first as Map<String, dynamic>);
        copy['scheduledAt'] = '2026-09-22T07:00:00+02:00';
        doses.add(copy);
        final other = Map<String, dynamic>.from(doses.first as Map<String, dynamic>);
        other['medicationId'] = 7;
        doses.add(other);
      }));
      expect(ok.doses, hasLength(4));
    });

    test('rejects two doses whose times differ only below millisecond precision', () {
      // Dose.toRow stores millisecondsSinceEpoch and replaceAll inserts with
      // ConflictAlgorithm.ignore, so 07:00:00.000100 vs 07:00:00.000900 collapse to
      // one slot and one dose would restore silently short. The duplicate check
      // must key on milliseconds, not on DateTime's microsecond equality.
      expect(
        () => Backup.decode(tampered((j) {
          final doses = j['doses'] as List<dynamic>;
          final first = doses.first as Map<String, dynamic>;
          final copy = Map<String, dynamic>.from(first);
          copy['scheduledAt'] = DateTime.parse(first['scheduledAt'] as String)
              .add(const Duration(microseconds: 900))
              .toIso8601String();
          doses.add(copy);
        })),
        throwsFormatException,
      );
    });

    test('a millisecond timestamp round-trips byte-for-byte', () {
      final backup = Backup(
        exportedAt: DateTime(2026, 9, 24, 22, 10, 0, 250),
        medications: const [
          Medication(id: 6, name: 'Meds', timesOfDay: [420], daysOfWeek: Medication.everyDay),
        ],
        doses: [
          Dose(
            medicationId: 6,
            scheduledAt: morning,
            status: DoseStatus.taken,
            actionedAt: DateTime(2026, 9, 21, 19, 19, 0, 750),
            firedAt: morning,
          ),
        ],
      );

      final encoded = backup.encode();

      expect(encoded, contains('.250'), reason: 'sub-second digits are written');
      expect(encoded, contains('.750'));
      final restored = Backup.decode(encoded);
      expect(restored.encode(), encoded,
          reason: 'decode(encode(x)) with milliseconds must be byte-for-byte too');
      expect(restored.exportedAt.millisecond, 250);
      expect(restored.doses.single.actionedAt?.millisecond, 750);
    });

    test('rejects a stored "missed" status -- missed is derived, never saved', () {
      expect(
        () => Backup.decode(tampered((j) => (j['doses'] as List).first['status'] = 'missed')),
        throwsFormatException,
      );
    });

    test('rejects an impossible time of day', () {
      expect(
        () => Backup.decode(
            tampered((j) => (j['medications'] as List).first['times'] = ['25:00'])),
        throwsFormatException,
      );
    });

    test('encode refuses a time outside 00:00..23:59 instead of normalising it', () {
      // A hand-edited database row can hold such a value: fromRow drops bad days
      // but keeps any parsed time. formatTime would silently write 1500 as
      // "01:00", and a restore would then arm a different schedule, so encode
      // must throw and let BackupService report it instead of writing the file.
      for (final bad in [-5, 1440, 1500]) {
        final backup = Backup(
          exportedAt: DateTime(2026, 9, 24, 22, 10),
          medications: [
            Medication(
                id: 1, name: 'M', timesOfDay: [bad], daysOfWeek: Medication.everyDay),
          ],
          doses: const [],
        );
        expect(() => backup.encode(), throwsFormatException,
            reason: 'time $bad cannot be written as HH:mm faithfully');
      }
    });

    test('rejects minutes that are not two digits, e.g. "7:5"', () {
      expect(
        () => Backup.decode(
            tampered((j) => (j['medications'] as List).first['times'] = ['7:5'])),
        throwsFormatException,
        reason: 'a hand-repaired file must not sneak a one-digit minute through',
      );
    });

    test('accepts a medication with no dose records yet', () {
      final json = jsonDecode(sample().encode()) as Map<String, dynamic>;
      json['doses'] = <dynamic>[];

      final restored = Backup.decode(jsonEncode(json));

      expect(restored.medications, hasLength(2),
          reason: 'a fresh medication has no doses -- that is valid, not damaged');
      expect(restored.doses, isEmpty);
    });

    test('rejects a missing required field instead of restoring half a backup', () {
      expect(
        () => Backup.decode(tampered((j) => (j['medications'] as List).first.remove('name'))),
        throwsFormatException,
      );
    });

    test('keeps a soft-deleted medication and its dose history through a round-trip', () {
      final backup = Backup(
        exportedAt: DateTime(2026, 9, 24, 22, 10),
        medications: [
          Medication(
            id: 6,
            name: 'Meds',
            timesOfDay: [420],
            daysOfWeek: Medication.everyDay,
            deleted: true,
          ),
        ],
        doses: [
          Dose(
            medicationId: 6,
            scheduledAt: morning,
            status: DoseStatus.taken,
            actionedAt: DateTime(2026, 9, 21, 19, 19),
            firedAt: morning,
          ),
        ],
      );

      final restored = Backup.decode(backup.encode());

      expect(restored.medications, hasLength(1));
      expect(restored.medications.single.deleted, isTrue);
      // The deleted med's dose history must survive -- that's the whole point of
      // the soft delete.
      expect(restored.doses, hasLength(1));
      expect(restored.doses.single.medicationId, 6);
      expect(restored.doses.single.status, DoseStatus.taken);
    });

    test('a backup from before the deleted flag decodes as not deleted', () {
      final json = jsonDecode(sample().encode()) as Map<String, dynamic>;
      for (final m in json['medications'] as List<dynamic>) {
        (m as Map<String, dynamic>).remove('deleted');
      }

      final restored = Backup.decode(jsonEncode(json));

      expect(restored.medications, hasLength(2));
      expect(restored.medications.every((m) => !m.deleted), isTrue);
    });

    test('formats 1 and 2, from before pausing, still decode', () {
      for (final format in [1, 2]) {
        final restored = Backup.decode(tampered((j) {
          j['format'] = format;
          for (final m in j['medications'] as List<dynamic>) {
            (m as Map<String, dynamic>).remove('activeChangedAt');
          }
        }));
        expect([for (final m in restored.medications) (m.active, m.activeChangedAt)],
            [(true, null), (false, null)]);
      }
    });
  });

  group('Backup files', () {
    test('one file per day, named by date', () {
      expect(Backup.fileNameFor(DateTime(2026, 9, 4, 23, 59)),
          'dosekeeper-backup-2026-09-04.json');
      expect(Backup.dayOf('dosekeeper-backup-2026-09-04.json'), '2026-09-04');
    });

    test('lists only its own files, newest first', () {
      expect(
        Backup.newestFirst([
          'dosekeeper-backup-2026-09-22.json',
          'holiday.jpg',
          'dosekeeper-backup-2026-09-24.json',
          'dosekeeper-backup-2026-09-24 (1).json',
          'dosekeeper-backup-2026-09-24.tmp.json',
          'dosekeeper-backup-2026-09-23.json',
        ]),
        [
          'dosekeeper-backup-2026-09-24.json',
          'dosekeeper-backup-2026-09-23.json',
          'dosekeeper-backup-2026-09-22.json',
        ],
      );
    });

    test('prunes only the oldest of its own files, never anything else', () {
      final names = [
        for (var day = 1; day <= 16; day++)
          Backup.fileNameFor(DateTime(2026, 9, day)),
        'notes.json',
      ];

      expect(Backup.toPrune(names, keep: 14), [
        'dosekeeper-backup-2026-09-02.json',
        'dosekeeper-backup-2026-09-01.json',
      ]);
    });

    test('prunes nothing while under the limit', () {
      expect(Backup.toPrune(['dosekeeper-backup-2026-09-24.json'], keep: 14), isEmpty);
    });

    test('prunes nothing when exactly keep files exist', () {
      final names = [
        for (var day = 1; day <= 14; day++) Backup.fileNameFor(DateTime(2026, 9, day)),
      ];

      expect(Backup.toPrune(names, keep: BackupService.keepDays), isEmpty);
    });

    test('sorts newest first across a year boundary', () {
      expect(
        Backup.newestFirst([
          'dosekeeper-backup-2026-01-05.json',
          'dosekeeper-backup-2025-12-31.json',
        ]),
        [
          'dosekeeper-backup-2026-01-05.json',
          'dosekeeper-backup-2025-12-31.json',
        ],
      );
    });

    test('a file name round-trips through fileNameFor and dayOf', () {
      final name = Backup.fileNameFor(DateTime(2026, 12, 31, 23, 59));

      expect(name, 'dosekeeper-backup-2026-12-31.json');
      expect(Backup.dayOf(name), '2026-12-31');
      expect(Backup.isBackupFileName(name), isTrue);
    });
  });
}
