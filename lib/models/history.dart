import 'medication.dart';

/// One row of the History page: a scheduled dose (with its status) or an
/// as-needed log. Pure data plus the grouping below, so the History screen's
/// layout can be unit-tested without widgets.
class HistoryEntry {
  const HistoryEntry.dose(this.dose, this.med) : log = null;
  const HistoryEntry.prn(this.log, this.med) : dose = null;

  final Dose? dose;
  final PrnLog? log;
  final Medication med;

  /// The instant this entry happened at: the scheduled time for a dose, the
  /// exact time it was taken for a PRN log.
  DateTime get at => dose?.scheduledAt ?? log!.takenAt;

  bool get isPrn => log != null;
}

/// One day of the History page, newest entries first.
class HistoryDay {
  const HistoryDay(this.day, this.entries);

  final DateTime day; // midnight of that day
  final List<HistoryEntry> entries;
}

/// Groups [doses] and [prnLogs] into days, newest day first and newest entry
/// first within a day. [meds] maps id -> medication (deleted ones included:
/// history is kept for them, so they still need names). [filterMedicationId]
/// limits the result to one medication; null keeps everything. Entries whose
/// medication is missing from [meds] are dropped -- they cannot be shown.
List<HistoryDay> groupHistory(
  List<Dose> doses,
  List<PrnLog> prnLogs,
  Map<int?, Medication> meds, {
  int? filterMedicationId,
}) {
  final entries = <HistoryEntry>[
    for (final d in doses)
      if (meds.containsKey(d.medicationId) &&
          (filterMedicationId == null || d.medicationId == filterMedicationId))
        HistoryEntry.dose(d, meds[d.medicationId]!),
    for (final l in prnLogs)
      if (meds.containsKey(l.medicationId) &&
          (filterMedicationId == null || l.medicationId == filterMedicationId))
        HistoryEntry.prn(l, meds[l.medicationId]!),
  ]..sort((a, b) => b.at.compareTo(a.at));

  final days = <DateTime, List<HistoryEntry>>{};
  for (final e in entries) {
    final day = DateTime(e.at.year, e.at.month, e.at.day);
    (days[day] ??= []).add(e); // already newest-first within the day
  }
  return [
    for (final day in days.keys.toList()..sort((a, b) => b.compareTo(a)))
      HistoryDay(day, days[day]!),
  ];
}
