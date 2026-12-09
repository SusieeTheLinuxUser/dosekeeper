import 'package:intl/intl.dart';

/// A medication the user takes on a repeating schedule.
class Medication {
  const Medication({
    this.id,
    required this.name,
    this.dosage = '',
    required this.timesOfDay,
    required this.daysOfWeek,
    this.active = true,
    this.notes = '',
    this.deleted = false,
  });

  final int? id;
  final String name;
  final String dosage;

  /// Minutes past midnight, e.g. 8:30 -> 510. Sorted ascending.
  final List<int> timesOfDay;

  /// ISO weekdays: 1 = Monday ... 7 = Sunday.
  final Set<int> daysOfWeek;

  final bool active;
  final String notes;

  /// Soft delete: the row stays so its dose history survives. `deleteMedication`
  /// sets this instead of removing the row -- a hard delete cascaded and took the
  /// whole history with it, while the confirm dialog promised it was kept.
  final bool deleted;

  static const everyDay = {1, 2, 3, 4, 5, 6, 7};

  bool occursOn(DateTime day) => daysOfWeek.contains(day.weekday);

  /// True if this exact date+time-of-day is still a real dose under this medication's
  /// *current* schedule. Used to tell a legitimately-scheduled dose apart from an
  /// orphan: a dose row created before the medication's times/days were edited, which
  /// would otherwise sit in the database forever, still pending, still getting a real
  /// alarm armed for it -- invisible in the editor because it no longer belongs to any
  /// time the medication actually lists.
  ///
  /// Compared as instants, not as "hour * 60 + minute": a time inside the spring-forward
  /// gap gets shifted by DateTime, and the shifted hour would look like an orphan.
  /// The day before is checked too: where the gap starts at 23:00 (America/Nuuk), a
  /// 23:30 slot lands on the next calendar day.
  bool coversSlot(DateTime scheduledAt) =>
      active &&
      [0, 1].any((back) {
        final day = DateTime(scheduledAt.year, scheduledAt.month, scheduledAt.day - back);
        return occursOn(day) &&
            timesOfDay.any((t) => DateTime(day.year, day.month, day.day, 0, t) == scheduledAt);
      });

  /// Formats "minutes past midnight" as e.g. "09:00".
  static String formatTime(int minutes) =>
      DateFormat('HH:mm').format(DateTime(2000, 1, 1, 0, minutes));

  Medication copyWith({
    int? id,
    String? name,
    String? dosage,
    List<int>? timesOfDay,
    Set<int>? daysOfWeek,
    bool? active,
    String? notes,
    bool? deleted,
  }) =>
      Medication(
        id: id ?? this.id,
        name: name ?? this.name,
        dosage: dosage ?? this.dosage,
        timesOfDay: timesOfDay ?? this.timesOfDay,
        daysOfWeek: daysOfWeek ?? this.daysOfWeek,
        active: active ?? this.active,
        notes: notes ?? this.notes,
        deleted: deleted ?? this.deleted,
      );

  Map<String, Object?> toRow() => {
        if (id != null) 'id': id,
        'name': name,
        'dosage': dosage,
        'times_of_day': timesOfDay.join(','),
        'days_of_week': daysOfWeek.join(','),
        'active': active ? 1 : 0,
        'notes': notes,
        'deleted': deleted ? 1 : 0,
      };

  static Medication fromRow(Map<String, Object?> row) => Medication(
        id: row['id'] as int?,
        // The name is NOT NULL in the schema, but a hand-edited row can hold
        // null: one throw here used to kill every load, backup and sync.
        // dosage and notes below read the same way.
        name: (row['name'] as String?) ?? '',
        dosage: (row['dosage'] as String?) ?? '',
        timesOfDay: _parseInts(row['times_of_day'] as String?).toList()..sort(),
        // Days outside 1..7 are dropped, not kept: the list page maps each
        // day through names[d - 1], so a kept 0 or 9 crashes its build, and
        // a never-matching day would leave the med ringing nothing.
        daysOfWeek: _parseInts(row['days_of_week'] as String?)
            .where((d) => d >= 1 && d <= 7)
            .toSet(),
        active: (row['active'] as int? ?? 1) == 1,
        notes: (row['notes'] as String?) ?? '',
        // `?? 0` so rows from before the column existed read as not deleted.
        deleted: (row['deleted'] as int? ?? 0) == 1,
      );

  /// Times are minutes past midnight, days are ISO weekdays; both arrive as
  /// comma-separated text. Rows are written only by the editor and restores,
  /// but a hand-edited row can hold anything: one unparseable token ("7:5")
  /// used to throw out of every query. Unreadable tokens are skipped, the way
  /// the blank-token filter already tolerated empty ones -- the med stays
  /// visible (its editor shows what survived) instead of the app refusing to
  /// load.
  static Iterable<int> _parseInts(String? raw) => (raw ?? '')
      .split(',')
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .map(int.tryParse)
      .whereType<int>();
}

enum DoseStatus { pending, taken, skipped, missed }

/// One scheduled occurrence of a medication.
class Dose {
  const Dose({
    this.id,
    required this.medicationId,
    required this.scheduledAt,
    this.status = DoseStatus.pending,
    this.actionedAt,
    this.firedAt,
  });

  final int? id;
  final int medicationId;
  final DateTime scheduledAt;
  final DoseStatus status;
  final DateTime? actionedAt;

  /// When the alarm actually rang, per the native receiver -- independent of
  /// [actionedAt], which is when the user responded (if they did). Null means either
  /// the alarm hasn't fired yet, or (for doses from before this field existed) it's
  /// simply unknown. Used to tell "never rang" (a real bug) apart from "rang and was
  /// ignored" (not a bug) for missed doses.
  final DateTime? firedAt;

  /// Grace period before a pending dose counts as missed.
  static const missedAfter = Duration(hours: 2);

  DoseStatus effectiveStatus(DateTime now) =>
      status == DoseStatus.pending && now.isAfter(scheduledAt.add(missedAfter))
          ? DoseStatus.missed
          : status;

  Map<String, Object?> toRow() => {
        if (id != null) 'id': id,
        'medication_id': medicationId,
        'scheduled_at': scheduledAt.millisecondsSinceEpoch,
        'status': status.name,
        'actioned_at': actionedAt?.millisecondsSinceEpoch,
        'fired_at': firedAt?.millisecondsSinceEpoch,
      };

  /// Null when the row is too damaged to be a dose at all: the schema marks
  /// medication_id and scheduled_at NOT NULL, but a hand-corrupted row can hold
  /// null there, and one such row must not throw out of every query (load, sync,
  /// backup) -- callers skip it, the way Medication.fromRow tolerates a null name.
  static Dose? fromRow(Map<String, Object?> row) {
    final medicationId = row['medication_id'];
    final scheduledAt = row['scheduled_at'];
    if (medicationId is! int || scheduledAt is! int) return null;
    return Dose(
      id: row['id'] as int?,
      medicationId: medicationId,
      scheduledAt: DateTime.fromMillisecondsSinceEpoch(scheduledAt),
      status: DoseStatus.values.firstWhere(
        (s) => s.name == row['status'],
        orElse: () => DoseStatus.pending,
      ),
      actionedAt: row['actioned_at'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(row['actioned_at'] as int),
      firedAt: row['fired_at'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(row['fired_at'] as int),
    );
  }
}
