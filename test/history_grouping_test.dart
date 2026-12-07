import 'package:dosekeeper/models/history.dart';
import 'package:dosekeeper/models/medication.dart';
import 'package:flutter_test/flutter_test.dart';

/// The History page's grouping: scheduled doses and as-needed logs merged into
/// day groups, newest day first, newest entry first within a day, with an
/// optional per-medication filter. Pure function, no database.
void main() {
  final scheduled = Medication(
    id: 1,
    name: 'Sertraline',
    timesOfDay: const [540],
    daysOfWeek: Medication.everyDay,
  );
  final prn = Medication(
    id: 2,
    name: 'Pain relief',
    timesOfDay: const [],
    daysOfWeek: const {},
    asNeeded: true,
  );
  final deleted = Medication(
    id: 3,
    name: 'Old med',
    timesOfDay: const [1200],
    daysOfWeek: Medication.everyDay,
    deleted: true,
  );
  final meds = {for (final m in [scheduled, prn, deleted]) m.id!: m};

  final doses = [
    Dose(
      medicationId: 1,
      scheduledAt: DateTime(2026, 12, 6, 9, 0),
      status: DoseStatus.taken,
      actionedAt: DateTime(2026, 12, 6, 9, 7),
    ),
    Dose(
      medicationId: 1,
      scheduledAt: DateTime(2026, 12, 6, 21, 0),
      status: DoseStatus.skipped,
      actionedAt: DateTime(2026, 12, 6, 21, 2),
    ),
    Dose(
      medicationId: 1,
      scheduledAt: DateTime(2026, 12, 7, 9, 0),
      status: DoseStatus.pending,
    ),
    Dose(
      medicationId: 3,
      scheduledAt: DateTime(2026, 12, 5, 12, 0),
      status: DoseStatus.taken,
      actionedAt: DateTime(2026, 12, 5, 12, 3),
    ),
  ];
  final logs = [
    PrnLog(medicationId: 2, takenAt: DateTime(2026, 12, 6, 15, 30)),
    PrnLog(medicationId: 2, takenAt: DateTime(2026, 12, 6, 8, 0)),
    PrnLog(medicationId: 2, takenAt: DateTime(2026, 12, 4, 22, 0)),
  ];

  test('merges doses and PRN logs into day groups, newest first', () {
    final days = groupHistory(doses, logs, meds);

    expect(days.map((d) => d.day).toList(), [
      DateTime(2026, 12, 7),
      DateTime(2026, 12, 6),
      DateTime(2026, 12, 5),
      DateTime(2026, 12, 4),
    ]);

    final day6 = days[1];
    expect(day6.entries.map((e) => e.at).toList(), [
      DateTime(2026, 12, 6, 21, 0), // skipped dose
      DateTime(2026, 12, 6, 15, 30), // PRN log
      DateTime(2026, 12, 6, 9, 0), // taken dose
      DateTime(2026, 12, 6, 8, 0), // PRN log
    ], reason: 'newest entry first within the day, across both kinds');
    expect(day6.entries[1].isPrn, isTrue);
    expect(day6.entries[0].isPrn, isFalse);
    expect(day6.entries[1].med.name, 'Pain relief');
  });

  test('a day with only PRN logs still shows', () {
    final days = groupHistory(doses, logs, meds);
    final day4 = days.singleWhere((d) => d.day == DateTime(2026, 12, 4));
    expect(day4.entries, hasLength(1));
    expect(day4.entries.single.isPrn, isTrue);
  });

  test('deleted medications keep their history and get names', () {
    final days = groupHistory(doses, logs, meds);
    final day5 = days.singleWhere((d) => d.day == DateTime(2026, 12, 5));
    expect(day5.entries.single.med.deleted, isTrue);
    expect(day5.entries.single.med.name, 'Old med');
  });

  test('filter by medication keeps only that medication, both kinds', () {
    final prnOnly = groupHistory(doses, logs, meds, filterMedicationId: 2);
    expect(prnOnly.map((d) => d.day).toList(), [
      DateTime(2026, 12, 6),
      DateTime(2026, 12, 4),
    ]);
    expect(prnOnly.every((d) => d.entries.every((e) => e.med.id == 2)), isTrue);

    final schedOnly = groupHistory(doses, logs, meds, filterMedicationId: 1);
    expect(schedOnly.expand((d) => d.entries).every((e) => !e.isPrn), isTrue);
    expect(schedOnly.expand((d) => d.entries).length, 3);
  });

  test('empty history groups to nothing', () {
    expect(groupHistory(const [], const [], meds), isEmpty);
  });

  test('entries of an unknown medication are dropped, not crashing', () {
    final orphanDoses = [
      Dose(medicationId: 99, scheduledAt: DateTime(2026, 12, 6, 9)),
    ];
    final orphanLogs = [
      PrnLog(medicationId: 99, takenAt: DateTime(2026, 12, 6, 10)),
    ];
    expect(groupHistory(orphanDoses, const [], meds), isEmpty);
    expect(groupHistory(const [], orphanLogs, meds), isEmpty);
  });
}
