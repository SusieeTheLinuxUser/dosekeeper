import 'package:intl/intl.dart';

/// A medication the user takes on a repeating schedule, or -- when [asNeeded] --
/// one they take ad hoc and log by hand.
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
    this.asNeeded = false,
    this.minGapMinutes,
    this.maxDosesPer24h,
    this.activeChangedAt,
    this.scheduleUnreadable = false,
    this.limitsUnreadable = false,
    this.flagsUnreadable = false,
  });

  final int? id;
  final String name;
  final String dosage;

  /// Minutes past midnight, e.g. 8:30 -> 510. Sorted ascending. Empty for an
  /// as-needed medication: it has no schedule.
  final List<int> timesOfDay;

  /// ISO weekdays: 1 = Monday ... 7 = Sunday. Empty for an as-needed medication.
  final Set<int> daysOfWeek;

  /// False while paused: no alarms, and no doses to take or miss. The history stays.
  final bool active;

  /// When it was last paused (if not [active]) or resumed. Null if it never was.
  final DateTime? activeChangedAt;

  final String notes;

  /// True for a PRN ("as needed") medication: no times, no weekdays, no alarms,
  /// never materialised as scheduled doses. Doses are logged by hand instead.
  final bool asNeeded;

  /// Optional safety limits for an as-needed medication. Null = no limit.
  /// A limit is a warning before logging, never a block.
  final int? minGapMinutes;
  final int? maxDosesPer24h;

  /// Soft delete: the row stays so its dose history survives. `deleteMedication`
  /// sets this instead of removing the row -- a hard delete cascaded and took the
  /// whole history with it, while the confirm dialog promised it was kept.
  final bool deleted;

  /// Set only by [fromRow]: the stored times or days were not text, so the
  /// empty schedule is a failed read, not a medicine with no doses. Existing
  /// pending doses must keep their alarms until the row is repaired.
  final bool scheduleUnreadable;

  /// Set only by [fromRow]: a stored as-needed limit was not an integer.
  /// Null then means "could not read", not "no limit".
  final bool limitsUnreadable;

  /// Set only by [fromRow]: active, deleted or as-needed was not a flag the
  /// app wrote. A backup must not turn that guess into a restored setting.
  final bool flagsUnreadable;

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
      // An as-needed medication never covers a scheduled slot: it has no schedule,
      // so any still-pending dose row of it is an orphan and gets reconciled away.
      !asNeeded &&
      // The stored schedule could not be read. Keep the doses already made:
      // treating them as removed would cancel alarms for times that may still
      // be on the real schedule.
      (scheduleUnreadable ||
      [0, 1].any((back) {
        final day = DateTime(scheduledAt.year, scheduledAt.month, scheduledAt.day - back);
        return occursOn(day) &&
            timesOfDay.any((t) => DateTime(day.year, day.month, day.day, 0, t) == scheduledAt);
      }));

  /// True for a slot that was already missed when this medication was last resumed. It came
  /// due during the pause (or before it), so resuming must not add it or warn about it.
  /// A resume time after [now] means a wrong clock back then: it says nothing.
  bool overAtResume(DateTime scheduledAt, DateTime now) {
    final resumed = active ? activeChangedAt : null;
    return resumed != null &&
        !resumed.isAfter(now) &&
        resumed.isAfter(scheduledAt.add(Dose.missedAfter));
  }

  /// True for a dose that came due in the pause this medication is in now. It can't be missed:
  /// without an answer, the next sync removes it.
  bool dueInPause(DateTime scheduledAt) {
    final paused = active || deleted ? null : activeChangedAt;
    return paused != null && !scheduledAt.isBefore(paused);
  }

  /// For a paused medication: "Paused since 12 Dec 2026".
  String get pausedLabel => activeChangedAt == null
      ? 'Paused'
      : 'Paused since ${DateFormat('d MMM yyyy').format(activeChangedAt!)}';

  /// Formats "minutes past midnight" as e.g. "09:00".
  static String formatTime(int minutes) =>
      DateFormat('HH:mm').format(DateTime(2000, 1, 1, 0, minutes));

  /// Sentinel for [copyWith]: an omitted nullable argument keeps the current
  /// value, an explicit null clears it. The PRN limits are nullable, and the
  /// editor must be able to clear a stored limit back to "no limit" -- with a
  /// plain `?? this.x` fallback, passing null would keep the old limit.
  static const _unset = Object();

  Medication copyWith({
    int? id,
    String? name,
    String? dosage,
    List<int>? timesOfDay,
    Set<int>? daysOfWeek,
    bool? active,
    String? notes,
    bool? deleted,
    bool? asNeeded,
    Object? minGapMinutes = _unset,
    Object? maxDosesPer24h = _unset,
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
        asNeeded: asNeeded ?? this.asNeeded,
        minGapMinutes: minGapMinutes == _unset
            ? this.minGapMinutes
            : minGapMinutes as int?,
        maxDosesPer24h: maxDosesPer24h == _unset
            ? this.maxDosesPer24h
            : maxDosesPer24h as int?,
        activeChangedAt: activeChangedAt,
        scheduleUnreadable: scheduleUnreadable,
        limitsUnreadable: limitsUnreadable,
        flagsUnreadable: flagsUnreadable,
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
        'as_needed': asNeeded ? 1 : 0,
        'min_gap_minutes': minGapMinutes,
        'max_per_24h': maxDosesPer24h,
        'active_changed_at': activeChangedAt?.millisecondsSinceEpoch,
      };

  static Medication fromRow(Map<String, Object?> row) => Medication(
        id: row['id'] is int ? row['id'] as int : null,
        // The name is NOT NULL in the schema, but a hand-edited row can hold
        // null: one throw here used to kill every load, backup and sync.
        // dosage and notes below read the same way. A wrong type is dropped
        // the same way: SQLite keeps whatever was written, and one bad row
        // must not stop every other medicine's alarms.
        name: _text(row['name']),
        dosage: _text(row['dosage']),
        timesOfDay: _parseInts(_textOrNull(row['times_of_day'])).toList()..sort(),
        // Days outside 1..7 are dropped, not kept: the list page maps each
        // day through names[d - 1], so a kept 0 or 9 crashes its build, and
        // a never-matching day would leave the med ringing nothing.
        daysOfWeek: _parseInts(_textOrNull(row['days_of_week']))
            .where((d) => d >= 1 && d <= 7)
            .toSet(),
        active: _flag(row['active'], fallback: true),
        notes: _text(row['notes']),
        // fallback false so rows from before the column existed read as not deleted.
        deleted: _flag(row['deleted'], fallback: false),
        // Same for the v4 columns: a row from before them reads as a plain
        // scheduled medication with no limits.
        asNeeded: _flag(row['as_needed'], fallback: false),
        minGapMinutes: _optInt(row['min_gap_minutes']),
        maxDosesPer24h: _optInt(row['max_per_24h']),
        scheduleUnreadable: _unreadableText(row['times_of_day']) ||
            _unreadableText(row['days_of_week']),
        limitsUnreadable: _unreadableInt(row['min_gap_minutes']) ||
            _unreadableInt(row['max_per_24h']),
        flagsUnreadable: _unreadableFlag(row['active']) ||
            _unreadableFlag(row['deleted']) ||
            _unreadableFlag(row['as_needed']),
        activeChangedAt: switch (row['active_changed_at']) {
          final int ms when ms >= -Dose._maxEpochMs && ms <= Dose._maxEpochMs =>
            DateTime.fromMillisecondsSinceEpoch(ms),
          _ => null,
        },
      );

  static String _text(Object? value) => value is String ? value : '';

  static String? _textOrNull(Object? value) => value is String ? value : null;

  static bool _flag(Object? value, {required bool fallback}) => switch (value) {
        final int n => n == 1,
        final bool b => b,
        _ => fallback,
      };

  static int? _optInt(Object? value) => value is int ? value : null;

  static bool _unreadableText(Object? value) =>
      value != null && value is! String;

  static bool _unreadableInt(Object? value) => value != null && value is! int;

  static bool _unreadableFlag(Object? value) =>
      value != null && value is! int && value is! bool;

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
  /// The same holds for a time column that isn't an int, or is outside what DateTime
  /// can hold: both used to throw out of every query instead of skipping the row.
  static Dose? fromRow(Map<String, Object?> row) {
    bool valid(Object? ms) => ms is int && ms >= -_maxEpochMs && ms <= _maxEpochMs;
    final medicationId = row['medication_id'];
    final scheduledAt = row['scheduled_at'];
    final actionedAt = row['actioned_at'];
    final firedAt = row['fired_at'];
    if (medicationId is! int ||
        !valid(scheduledAt) ||
        (actionedAt != null && !valid(actionedAt)) ||
        (firedAt != null && !valid(firedAt))) {
      return null;
    }
    return Dose(
      id: row['id'] as int?,
      medicationId: medicationId,
      scheduledAt: DateTime.fromMillisecondsSinceEpoch(scheduledAt as int),
      status: DoseStatus.values.firstWhere(
        (s) => s.name == row['status'],
        orElse: () => DoseStatus.pending,
      ),
      actionedAt: actionedAt == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(actionedAt as int),
      firedAt:
          firedAt == null ? null : DateTime.fromMillisecondsSinceEpoch(firedAt as int),
    );
  }

  /// DateTime's range limit, in milliseconds either side of the epoch.
  static const _maxEpochMs = 8640000000000000;
}

/// One hand-logged dose of an as-needed (PRN) medication, at the exact time it
/// was taken. Lives in its own table: a PRN dose is not a scheduled occurrence,
/// so it never enters `doses` (nothing about it can be missed, armed or graded).
class PrnLog {
  const PrnLog({
    this.id,
    required this.medicationId,
    required this.takenAt,
  });

  final int? id;
  final int medicationId;
  final DateTime takenAt;

  Map<String, Object?> toRow() => {
        if (id != null) 'id': id,
        'medication_id': medicationId,
        'taken_at': takenAt.millisecondsSinceEpoch,
      };

  static PrnLog fromRow(Map<String, Object?> row) {
    final med = row['medication_id'];
    final at = row['taken_at'];
    // Skipping one would undercount the doses used for limit warnings.
    if (med is! int || at is! int || at < -8640000000000000 || at > 8640000000000000) {
      throw const FormatException('A damaged as-needed log could not be read.');
    }
    return PrnLog(
      id: row['id'] as int?,
      medicationId: med,
      takenAt: DateTime.fromMillisecondsSinceEpoch(at),
    );
  }
}

/// Pure checks for an as-needed medication's optional safety limits, kept out of
/// the UI and the database so they can be unit-tested on their own.
///
/// A limit is a warning shown before logging, never a block: the user can always
/// log anyway. This is not medical advice -- it only repeats the limits the user
/// set on the medication themselves.
class PrnLimits {
  /// The warning to show before logging a dose at [now], given the times already
  /// logged ([takenAts], any order). Null when no limit would be exceeded.
  static String? warningFor(
    Medication med,
    List<DateTime> takenAts,
    DateTime now,
  ) {
    final parts = <String>[];
    final gapMinutes = med.minGapMinutes;
    if (gapMinutes != null && takenAts.isNotEmpty) {
      final last = takenAts.reduce((a, b) => a.isAfter(b) ? a : b);
      final sinceLast = now.difference(last);
      // A clock that moved back (or a restored timestamp ahead of the current
      // clock) gives a negative elapsed time; it still counts as "just taken",
      // so clamp for the comparison and say so in the wording.
      if (sinceLast < Duration(minutes: gapMinutes)) {
        final elapsed = sinceLast.isNegative
            ? 'just now (clock moved back?)'
            : '${formatDuration(sinceLast)} ago';
        parts.add('Last dose was $elapsed, '
            'the minimum gap is ${formatDuration(Duration(minutes: gapMinutes))}');
      }
    }
    final maxPer24h = med.maxDosesPer24h;
    if (maxPer24h != null) {
      final windowStart = now.subtract(const Duration(hours: 24));
      final inWindow =
          takenAts.where((t) => !t.isBefore(windowStart)).length;
      if (inWindow >= maxPer24h) {
        parts.add('$inWindow in the last 24h, the limit is $maxPer24h');
      }
    }
    if (parts.isEmpty) return null;
    return '${parts.join('. ')}.';
  }

  /// "last taken 3h ago · 2 in last 24h", or "never taken".
  static String usageSummary(List<DateTime> takenAts, DateTime now) {
    if (takenAts.isEmpty) return 'never taken';
    final last = takenAts.reduce((a, b) => a.isAfter(b) ? a : b);
    final elapsed = now.difference(last);
    final windowStart = now.subtract(const Duration(hours: 24));
    final inWindow = takenAts.where((t) => !t.isBefore(windowStart)).length;
    // A stored timestamp later than the current clock (clock moved back since
    // logging, or a restored backup) would format as "-60m ago" -- say what
    // actually happened instead.
    final lastText = elapsed.isNegative
        ? '${DateFormat('HH:mm').format(last)} (clock moved back?)'
        : '${formatDuration(elapsed)} ago';
    return 'last taken $lastText · $inWindow in last 24h';
  }

  /// Compact "3h" / "45m" / "1h 30m", matching how the Today screen talks about gaps.
  static String formatDuration(Duration d) {
    if (d.inHours >= 1) {
      final minutes = d.inMinutes % 60;
      return minutes == 0 ? '${d.inHours}h' : '${d.inHours}h ${minutes}m';
    }
    return '${d.inMinutes}m';
  }
}
