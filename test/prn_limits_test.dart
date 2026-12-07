import 'package:dosekeeper/models/medication.dart';
import 'package:flutter_test/flutter_test.dart';

/// The PRN limit maths: the minimum gap between doses and the max doses per 24h
/// window, both optional, both warning-only. Pure functions, no database.
void main() {
  final now = DateTime(2026, 12, 10, 20, 0);

  Medication prn({int? minGapMinutes, int? maxPer24h}) => Medication(
        name: 'Pain relief',
        timesOfDay: const [],
        daysOfWeek: const {},
        asNeeded: true,
        minGapMinutes: minGapMinutes,
        maxDosesPer24h: maxPer24h,
      );

  group('minimum gap', () {
    test('no limit set means no warning, ever', () {
      final med = prn();
      expect(
        PrnLimits.warningFor(med, [now.subtract(const Duration(minutes: 1))], now),
        isNull,
      );
    });

    test('a dose inside the gap warns, naming both durations', () {
      final med = prn(minGapMinutes: 240); // 4h
      final warning = PrnLimits.warningFor(
        med,
        [now.subtract(const Duration(hours: 1))],
        now,
      );
      expect(warning, 'Last dose was 1h ago, the minimum gap is 4h.');
    });

    test('a dose exactly at the gap is allowed', () {
      final med = prn(minGapMinutes: 240);
      expect(
        PrnLimits.warningFor(
          med,
          [now.subtract(const Duration(hours: 4))],
          now,
        ),
        isNull,
      );
    });

    test('a dose past the gap is allowed', () {
      final med = prn(minGapMinutes: 240);
      expect(
        PrnLimits.warningFor(
          med,
          [now.subtract(const Duration(hours: 5))],
          now,
        ),
        isNull,
      );
    });

    test('the gap is measured from the most recent dose, not the oldest', () {
      final med = prn(minGapMinutes: 240);
      // Old dose 10h ago, recent dose 30m ago: the recent one decides.
      expect(
        PrnLimits.warningFor(
          med,
          [
            now.subtract(const Duration(hours: 10)),
            now.subtract(const Duration(minutes: 30)),
          ],
          now,
        ),
        'Last dose was 30m ago, the minimum gap is 4h.',
      );
    });

    test('fractional-hour gaps format as hours and minutes', () {
      final med = prn(minGapMinutes: 90); // 1h 30m
      expect(
        PrnLimits.warningFor(
          med,
          [now.subtract(const Duration(minutes: 45))],
          now,
        ),
        'Last dose was 45m ago, the minimum gap is 1h 30m.',
      );
    });

    test('no previous doses means no gap warning', () {
      final med = prn(minGapMinutes: 240);
      expect(PrnLimits.warningFor(med, const [], now), isNull);
    });
  });

  group('max doses per 24h', () {
    test('no limit set means no warning, however many were taken', () {
      final med = prn();
      final many = [
        for (var i = 0; i < 10; i++) now.subtract(Duration(hours: i)),
      ];
      expect(PrnLimits.warningFor(med, many, now), isNull);
    });

    test('reaching the limit warns on the next dose', () {
      final med = prn(maxPer24h: 2);
      final warning = PrnLimits.warningFor(
        med,
        [
          now.subtract(const Duration(hours: 1)),
          now.subtract(const Duration(hours: 3)),
        ],
        now,
      );
      expect(warning, '2 in the last 24h, the limit is 2.');
    });

    test('under the limit is allowed', () {
      final med = prn(maxPer24h: 3);
      expect(
        PrnLimits.warningFor(
          med,
          [
            now.subtract(const Duration(hours: 1)),
            now.subtract(const Duration(hours: 3)),
          ],
          now,
        ),
        isNull,
      );
    });

    test('doses exactly 24h ago still count as inside the window', () {
      final med = prn(maxPer24h: 1);
      expect(
        PrnLimits.warningFor(
          med,
          [now.subtract(const Duration(hours: 24))],
          now,
        ),
        '1 in the last 24h, the limit is 1.',
      );
    });

    test('doses just past 24h ago do not count', () {
      final med = prn(maxPer24h: 1);
      expect(
        PrnLimits.warningFor(
          med,
          [now.subtract(const Duration(hours: 24, minutes: 1))],
          now,
        ),
        isNull,
      );
    });

    test('only the window counts, not all of history', () {
      final med = prn(maxPer24h: 2);
      // 5 doses, but only 1 inside the last 24h.
      final old = [
        for (var i = 0; i < 5; i++)
          now.subtract(Duration(days: 2 + i)),
      ];
      expect(
        PrnLimits.warningFor(
          med,
          [...old, now.subtract(const Duration(hours: 2))],
          now,
        ),
        isNull,
      );
    });
  });

  group('both limits together', () {
    test('both warnings can appear in one message', () {
      final med = prn(minGapMinutes: 240, maxPer24h: 2);
      final warning = PrnLimits.warningFor(
        med,
        [
          now.subtract(const Duration(hours: 1)),
          now.subtract(const Duration(hours: 2)),
        ],
        now,
      );
      expect(
        warning,
        'Last dose was 1h ago, the minimum gap is 4h. '
        '2 in the last 24h, the limit is 2.',
      );
    });

    test('one limit tripped is enough for a warning', () {
      final med = prn(minGapMinutes: 240, maxPer24h: 5);
      expect(
        PrnLimits.warningFor(
          med,
          [now.subtract(const Duration(minutes: 10))],
          now,
        ),
        isNotNull,
      );
    });
  });

  group('copyWith sentinel', () {
    test('an omitted limit keeps the stored value, an explicit null clears it', () {
      final med = prn(minGapMinutes: 240, maxPer24h: 3);
      final kept = med.copyWith(name: 'Renamed');
      expect(kept.minGapMinutes, 240);
      expect(kept.maxDosesPer24h, 3);

      // The editor passes null when the user clears a field: that must clear
      // the stored limit, not keep it.
      final cleared = med.copyWith(minGapMinutes: null, maxDosesPer24h: null);
      expect(cleared.minGapMinutes, isNull);
      expect(cleared.maxDosesPer24h, isNull);
      expect(cleared.name, 'Pain relief');
    });
  });

  group('clock moved back (future timestamps)', () {
    test('a log timestamped later than now says so instead of "-60m ago"', () {
      final med = prn(minGapMinutes: 240);
      // The clock moved from 12:00 back to 11:00 after the 12:00 log.
      final future = now.add(const Duration(hours: 1));
      expect(
        PrnLimits.usageSummary([future], now),
        'last taken 21:00 (clock moved back?) · 1 in last 24h',
      );
      // The gap check still warns (a future log is "just taken"), with wording
      // that does not read as a negative duration.
      expect(
        PrnLimits.warningFor(med, [future], now),
        'Last dose was just now (clock moved back?), the minimum gap is 4h.',
      );
    });
  });

  group('usage summary', () {
    test('never taken', () {
      expect(PrnLimits.usageSummary(const [], now), 'never taken');
    });

    test('last taken and 24h count', () {
      expect(
        PrnLimits.usageSummary(
          [
            now.subtract(const Duration(hours: 3)),
            now.subtract(const Duration(hours: 5)),
            now.subtract(const Duration(days: 2)),
          ],
          now,
        ),
        'last taken 3h ago · 2 in last 24h',
      );
    });
  });
}
