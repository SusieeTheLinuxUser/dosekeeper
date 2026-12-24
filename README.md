# DoseKeeper

A medication reminder for Android that actually rings.

Built after a commercial Bluetooth pill dispenser and its companion app silently
failed to fire an alarm, causing a missed dose. This app deliberately owns nothing
but your phone: no hardware, no account, no server, and no network permission in release builds.

## Why it's built this way

A medication reminder that doesn't fire is worse than no reminder, because you
trusted it. Everything here is shaped around that:

- **`AlarmManager.setAlarmClock()`**, not `setExact` or a work queue. It's the only
  alarm API Android treats as a real user-facing alarm clock: exempt from Doze,
  unaffected by App Standby buckets, and visible in the status bar.
- **A second alarm 3 minutes after each dose**, in case Android loses the first one. While a dose
  rings, your phone can show that time as the next alarm. Your answer removes it.
- **A foreground service does the ringing**, so a killed activity can't silence it,
  and it plays on the alarm audio stream so it's audible on silent/vibrate.
- **A full-screen intent** takes over the lockscreen and turns the screen on. A
  heads-up notification you can sleep through isn't good enough.
- **The alarm screen is native**, not Flutter, so it can appear instantly from a
  cold process without waiting for a Dart engine to start.
- **The app surfaces its own failure modes.** If exact alarms are blocked or battery
  optimisation is enabled, the Today screen warns you and links straight to the fix.

### Aggressive OEM battery managers

Some Android skins (ColorOS/OxygenOS, MIUI, One UI, and others) kill background apps
well beyond stock Android's rules, and are a common cause of missed alarms. After
installing, allow the app to run in the background and disable battery optimisation
for it. The Today screen flags both if they're not set.

Also allow DoseKeeper to **auto-launch / start on boot** (on ColorOS: Settings → Apps →
DoseKeeper → allow auto launch). Android deletes alarms when the phone restarts, and
DoseKeeper re-arms them at boot, but some skins only let it do that with this setting on.

See [dontkillmyapp.com](https://dontkillmyapp.com) for per-manufacturer steps.

## Features

- Add and edit medications with multiple times per day and per-weekday schedules
- Full-screen ringing alarm with **Taken** / **Snooze** (default 10 min; choose 5, 10, 15, or 30 min on the Info page)
- Doses marked taken/skipped, with missed doses detected after a grace period of 2 hours.
  Until then a late-evening dose stays on the Today screen past midnight, marked as
  yesterday's
- **As-needed (PRN) medications**: no schedule or alarms — a "Took one" button on the
  Today screen logs each dose at the exact time, with optional safety limits (minimum
  hours between doses, max doses per 24h) that show a warning dialog, never block.
  A logged dose can be undone from the snackbar for a few seconds, or deleted later on
  the History tab
- **Dose history**: past doses by day (taken, skipped, missed, as-needed), for all
  medications or just one. A wrong entry can be changed there. **Export** saves the list as
  a CSV file for LibreOffice, Excel or Google Sheets, or to show a doctor. It is for reading
  only: to keep your data safe, turn on backups. (All in one column in Excel? Open it with
  Data → From Text/CSV)
- **Pause a medication** without deleting it (Medications tab): no alarms and no missed
  doses until you resume it. Its history stays
- **Home-screen widget**: the next dose at a glance, what is due now, or that today is
  done. Tap it to open Today. It only shows: you answer a dose in the app, on its alarm or
  on the missed-dose notification
- Medications and dose history stored locally in SQLite

- Persistent notification for any dose still outstanding past its grace period,
  until it's marked taken or skipped or you swipe the notification away
- A GitHub-style adherence grid on the Today screen
- Automatic daily backups to a folder you choose (it survives uninstalling the app),
  and restore from a backup file
- Optional Android Google backup, off unless you turn it on

![The home-screen widget: the next doses, two doses due now, and all done today](docs/home-widget.jpg)

## Building

```bash
flutter pub get
flutter build apk --debug
adb install -r build/app/outputs/flutter-apk/app-debug.apk
```

Install with `adb install -r`, which keeps the app's data. **Don't use `flutter install`**:
it always uninstalls the existing app first, which deletes all your medications and dose
history and cancels every alarm. `flutter run` can do the same if its install fails.
Turn on backups in the app (the backup icon) so a mistake like that can be undone.

Requires the Android SDK and Flutter 3.x.

## Status

Early. On one real phone a test alarm rang, screen-on and locked, and after that the alarms
rang on time for two whole nights. That's one phone, not proof — **verify it on your own
device before relying on it**, including at least one overnight test, and keep a backup
reminder.

## Licence

MIT, see [LICENSE](LICENSE).
