import 'package:flutter_test/flutter_test.dart';

import 'package:dosekeeper/models/medication.dart';

/// Rows are written only by the editor and restores, but an old or hand-edited
/// database can hold anything. One unreadable token used to throw out of every
/// query (killing every load, backup and sync), a null name crashed them the
/// same way, and out-of-range days later crashed the list page's subtitle
/// (names[d - 1] with d = 0 or 9 is a RangeError). The model reads such rows
/// tolerantly: the medication stays visible with what survived, instead of the
/// app refusing to load.
void main() {
  Map<String, Object?> row({
    String name = 'Hand edited',
    String times = '510',
    String days = '1,2,3,4,5,6,7',
  }) =>
      {
        'id': 1,
        'name': name,
        'times_of_day': times,
        'days_of_week': days,
      };

  test('a time token it cannot parse is skipped, not fatal', () {
    // "7:5" and "25:00" are what hand-edited times look like; the real slots
    // around them must survive.
    final med = Medication.fromRow(row(times: '510,7:5,540,25:00'));
    expect(med.timesOfDay, [510, 540]);
  });

  test('a day token it cannot parse is skipped, not fatal', () {
    final med = Medication.fromRow(row(days: '1,x,3'));
    expect(med.daysOfWeek, {1, 3});
  });

  test('day values outside 1..7 are dropped -- the list page indexes names by them', () {
    // The subtitle maps each day through names[d - 1]; keeping 0 or 9 makes
    // the whole medications page crash on build.
    final med = Medication.fromRow(row(days: '0,3,9'));
    expect(med.daysOfWeek, {3});
  });

  test('a null name reads as empty instead of crashing every load', () {
    final med = Medication.fromRow(
        {'name': null, 'times_of_day': '510', 'days_of_week': '1'});
    expect(med.name, '');
  });

  test('a wrong-typed column is dropped, not thrown out of every load', () {
    // SQLite stores whatever was written. A text gap or a real flag used to
    // throw out of every list, sync and backup, so no medicine's alarms ran.
    final med = Medication.fromRow({
      'id': 1,
      'name': 12,
      'dosage': true,
      'times_of_day': 510,
      'days_of_week': '1',
      'active': 'yes',
      'deleted': 'no',
      'as_needed': 1.0,
      'min_gap_minutes': '4h',
      'max_per_24h': 2.5,
    });
    expect(med.name, '');
    expect(med.dosage, '');
    expect(med.timesOfDay, isEmpty);
    expect(med.daysOfWeek, {1});
    expect(med.active, isTrue);
    expect(med.deleted, isFalse);
    expect(med.asNeeded, isFalse);
    expect(med.minGapMinutes, isNull);
    expect(med.maxDosesPer24h, isNull);
    expect(med.scheduleUnreadable, isTrue);
    expect(med.limitsUnreadable, isTrue);
    expect(med.flagsUnreadable, isTrue);
    expect(med.coversSlot(DateTime(2026, 12, 21, 8, 30)), isTrue,
        reason: 'an unreadable schedule must not orphan doses already made');
  });

  // --- edges that already behave, kept as coverage ---

  test('empty times and days parse to empty, with no crash', () {
    final med = Medication.fromRow(row(times: '', days: ''));
    expect(med.timesOfDay, isEmpty);
    expect(med.daysOfWeek, isEmpty);
  });

  test('missing optional columns read as their defaults', () {
    final med = Medication.fromRow(
        {'name': 'M', 'times_of_day': '510', 'days_of_week': '1'});
    expect(med.dosage, '');
    expect(med.notes, '');
    expect(med.active, isTrue);
    expect(med.deleted, isFalse);
  });

  test('an unknown dose status reads as pending, not a crash', () {
    final dose = Dose.fromRow({
      'medication_id': 1,
      'scheduled_at': DateTime(2026, 11, 29).millisecondsSinceEpoch,
      'status': 'weird',
    });
    expect(dose?.status, DoseStatus.pending);
  });

  test('a null medication_id or scheduled_at reads as no dose, not a crash', () {
    // The schema marks both NOT NULL, but a hand-corrupted row can hold null, and
    // one throw here used to kill every load, backup and sync. fromRow returns
    // null and the database queries skip the row.
    final at = DateTime(2026, 11, 29).millisecondsSinceEpoch;
    expect(Dose.fromRow({'medication_id': null, 'scheduled_at': at}), isNull);
    expect(Dose.fromRow({'medication_id': 1, 'scheduled_at': null}), isNull);
    expect(Dose.fromRow({'medication_id': 'x', 'scheduled_at': at}), isNull);
    expect(Dose.fromRow({}), isNull);
    // The intact row around them still reads.
    expect(Dose.fromRow({'medication_id': 1, 'scheduled_at': at})?.scheduledAt,
        DateTime(2026, 11, 29));
  });

  test('a damaged or out-of-range time column reads as no dose, not a crash', () {
    // DateTime.fromMillisecondsSinceEpoch throws outside +-8.64e15, and a text
    // value threw on the cast: either way every query (load, sync, backup) died
    // before the damaged-row guard could skip the row and refuse the backup.
    Map<String, Object?> dose(Map<String, Object?> extra) =>
        {'id': 1, 'medication_id': 1, 'scheduled_at': 0, ...extra};
    expect(Dose.fromRow(dose({'scheduled_at': 9999999999999999})), isNull);
    expect(Dose.fromRow(dose({'actioned_at': 'soon'})), isNull);
    expect(Dose.fromRow(dose({'fired_at': -9999999999999999})), isNull);
    expect(Dose.fromRow(dose({'fired_at': 5}))?.firedAt?.millisecondsSinceEpoch, 5);
    // abs() of the minimum 64-bit int is itself: an explicit range, not abs().
    expect(Dose.fromRow(dose({'scheduled_at': -9223372036854775808})), isNull);
  });

  test('a very long name with emoji and newlines round-trips', () {
    const name =
        'A very long medication name indeed, with 💊 emoji and\nnewlines\nin it';
    final med =
        Medication(id: 2, name: name, timesOfDay: [510], daysOfWeek: {1});
    expect(Medication.fromRow(med.toRow()).name, name);
  });

  test('duplicate times stay and stay sorted', () {
    final med = Medication.fromRow(row(times: '600,510,510'));
    expect(med.timesOfDay, [510, 510, 600],
        reason: 'materialise is idempotent per instant, so the duplicate '
            'collapses into one dose (covered in rearm_test)');
  });
}
