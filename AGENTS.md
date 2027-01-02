# DoseKeeper

Keep this file short: only what the next agent would get wrong without it. Delete what's outdated.
No progress logs; git and PRs have those. The owner switches between AI tools, and this file is the
only handoff. Details go into the matching file in `docs/`.

## What this is

A medication reminder for Android: Flutter screens and a native Kotlin alarm layer. No account, no
server, no network permission in release builds. It exists because a pill dispenser's own app didn't
ring and a real dose was missed.

**A reminder that doesn't fire is worse than none, because the user trusted it.** Reliability is the
product. Never trade it for cleaner code, battery life or convenience.

## Never do this

- **Never uninstall the app on the owner's phone, or run anything that can.** It deletes all medicines
  and history, every alarm and every permission. It happened once. The only way to install is:
  ```bash
  flutter build apk --debug
  adb install -r build/app/outputs/flutter-apk/app-debug.apk
  ```
  Never `flutter install` (it always uninstalls first, in any mode), `flutter run` (it does so when
  its install fails), `adb uninstall` or `pm clear`. If `adb install -r` fails, stop and ask.
- **Never put a release build on the phone.** It runs debug-signed builds from the owner's PC, and a
  build with another key only installs after an uninstall.
- **Undo every device fake in the same block** (`dumpsys battery`, `settings put`, `cmd`), and check
  that the undo ran. Destructive tests go on an emulator. Run `adb devices -l` first and put
  `-s <serial>` on every command.
- **No personal data in this public repo, its PRs or issues:** no medicine names, dose times or logs
  from the phone.
- **No session links on GitHub:** no `Claude-Session:` line and no `claude.ai/code/session_…` link in
  commits, PRs or comments. One "Generated with Claude Code" line in a PR is fine.
- **Don't tell the user to rely on it alone.** Say plainly that they should keep a backup reminder. It
  is not a medical device: no dosing advice, no claims of clinical reliability.

## Read this first

| Working on | Read |
|---|---|
| Arming, ringing, Taken, Snooze, missed doses, warnings on Today | [docs/alarms.md](docs/alarms.md) |
| Restart, locked phone, time zones, sync with the app closed | [docs/reboot.md](docs/reboot.md) |
| Database, upgrades, damaged rows, backups, restore, Google backup | [docs/data.md](docs/data.md) |
| Today, History, export, pause, as-needed medicines, widget | [docs/screens.md](docs/screens.md) |
| Trying it on an emulator or the phone, what was never tried there | [docs/testing.md](docs/testing.md) |
| A release or a dev build | [docs/releases.md](docs/releases.md) |
| Why something is the way it is | [docs/history.md](docs/history.md) |

## Alarm rules

Break one of these and a dose can stay silent, or ring after it was taken.

**Arming**
- Doses use `AlarmManager.setAlarmClock()`. Never `setExact`, never WorkManager.
- Never put `FLAG_RECEIVER_FOREGROUND` on the alarm. It would come sooner after a restart, but Android drops it
  when the app takes over 10 seconds to start.
- The scheduling rules live only in Dart (`DoseScheduler.sync`). The background sync runs that same
  code. Don't port it to Kotlin.
- `horizon` (8 days) must stay longer than any gap between syncs, a weekly medicine's included.
- Build times from date parts (`DoseScheduler.slot`), never by adding a `Duration` to midnight: that is
  wrong when the clocks change.
- Doses are armed again if they came due in the last 2 hours and never rang (new medicine, flight east).
- One failed step or refused alarm must never stop the others from being armed, and Today must say so.
- Keep old alarms until their replacements are saved, even without a recent answer. After a time-zone
  change on a full phone, they can be the only alarms left, including after a restart.
- Save new slots and move open doses in one SQL statement. A separate rollback after a failed
  save can undo Taken from the other engine on the shared connection.
- Arming the same ring again never moves it later while its time is still ahead (`AlarmScheduler.schedule`).
  Restart messages and syncs ask for 10 seconds from then, and any app can send some of those messages. With
  one every few seconds no dose ever rang. In its last seconds the alarm isn't set again and gets a spare:
  Android sets none less than 5 seconds ahead.
- Every dose of the next 2 days has a second alarm 3 minutes after the first (`FIRE_AGAIN`): Android 14+ loses an
  alarm when the app takes over 10 seconds to start. Not sooner: after two crashes within 2 minutes, Android gives
  the app no alarms until the user opens it. What cancels the first one cancels it too. A past dose that never rang
  and was moved loses only the second: after a restart, the first can be the only ring it gets.
- A dose that is no longer on the schedule: cancel its alarm first, delete the row only after that
  worked, and only while it is still pending. Never delete answered or missed doses.
  The one exception: unanswered doses that came due during the current pause (docs/screens.md).
- `sync()` looks once more after arming. Keep that: a dose answered in the meantime would ring.
- A dose answered under its old time holds back its replacement. Without that it rings twice, and
  someone takes a double dose. The exception is a dose that a flight east jumped over (`jumpedOver`).

**Ringing**
- `AlarmReceiver` records `fired_at` before anything else, except for an alarm it drops. It is the only
  proof that Android delivered an alarm. It doesn't prove that the sound played.
- Keep the alarm stream, the foreground service, the full-screen intent, the native alarm screen and
  full volume by default. Back must not close that screen (code and manifest).
- Keep the alarm's own notification group on Android 16+. Auto-grouping with a missed dose can
  block the lock screen even though sound plays.
- No `goAsync()` in `AlarmReceiver`, and nothing slow before the ring. The ring never waits for storage.
- Free the old player before every new ring, or Taken can't stop the sound.
- `AlarmService` calls `startForeground` for every `ACTION_RING`, even with nothing left to ring, or Android
  closes the app. `ACTION_STOP` doesn't need it.
- Android can hand over an alarm many seconds late, and then it can't be cancelled any more. Drop it only
  if the dose was answered after it went off (`armedAt`), or for a snooze that was answered or is over its
  2 hours (`suppressSnooze`). A second alarm for a dose that already rings leaves the sound alone.
  Everything else rings.
- Several doses can be due at once. The ring, the alarm screen and the Android 12 backup notification
  must list all of them, and answering some keeps it ringing for the rest.
- A dose leaves the restart registry only after `RingingDoseStore` has it on disk.
- If it is unclear whether a dose was answered, it rings.

**Answers**
- `commit()`, not `apply()`, for everything the alarm path reads back, and put the old value back when
  it fails.
- Save the answer first, then stop the ring. If saving or snoozing fails, it keeps ringing and says so.
- A native record (answer, `fired_at`) is deleted only after SQLite has it, and an answer only after the
  widget was told too. Never on read.
- Every Taken or Skip outside the alarm screen ends in `AlarmScheduler.cancel`. In Dart use
  `DoseScheduler.silence`, which tells the widget too. A new native way must also call
  `NextDoseWidget.refresh`.
- **Never cancel after a Snooze:** that removes the alarm it has just set, and nothing sets it again.
  An edit updates only the label on existing snooze alarms and their restart record (`refreshSnooze`).
- An answer never overwrites a newer one.
- On Today, only a successful update of the original pending id earns a confirmation, Undo or
  alarm cancellation. A sync can replace the row while the button is still on screen.
- Deleting a medicine: write the delete first, then cancel its alarms. The other way round, a failed
  write silences a medicine that is still there.
- A dose that must ring again (Undo, resume) needs `ringAgain`, or Android says "armed" and stays
  silent. Keep refused re-rings in `alarm_retries`. When the schedule changes during a sync,
  save the retry before cancelling a dose that can still move. Each run gets a new scheduler.

**Missed and snoozed**
- The 2 hours are in two places that must match: `Dose.missedAfter` and `LATE_RING_WINDOW_MS`.
- They count from the dose, or from the end of its snooze. A restart must never start them again.
- "Missed" is worked out, never stored.

**Restart**
- Android deletes all alarms on a restart. `BootReceiver` arms them again without Dart, from the
  registry and `RingingDoseStore`.
- It must work before the first unlock. Alarm preferences go through `DeviceStorage.prefs`, and what
  rings stays `directBootAware`. Only what ringing needs may be stored there: it is readable on a
  locked phone.
- A firing dose alarm must not re-arm the daily safety net.
- Back on the first page puts the app in the background, or the running sync is cut off.

## Data rules

- Keep `rollbackActiveTransactionOnOpen: true`, and don't close the database in the background sync. The
  app and the sync share one connection.
- No sqflite transactions, nor its `version`, `onCreate` or `onUpgrade`: closing the app inside one locks
  the database. Use one batch with `apply()`. `commit()` opens a transaction itself.
- Every upgrade step must also work on a file that already has its change. Add a migration test.
- Deleting a medicine is a soft delete. A real one takes its history along.
- Saving a medicine in the editor never changes `active` or `deleted`. An old copy would silently pause
  or revive it.
- A damaged row is skipped, but its alarm is still cancelled and its answer still stored, by raw id.
- Never write a backup that is empty, wouldn't restore, or could miss doses or answers. It would replace
  the good one.
- A picked backup folder is not used until the user has answered "restore or keep?".
- Restore: store waiting answers, replace all in one SQL statement, and only then cancel old alarms.
  Keep the temporary staging tables and trigger. A separate rollback can undo a concurrent Taken.
  Read pending doses before medicines in orphan cleanup, or a restore can lose its new alarms.
  Whatever comes after that transaction is saved in it, never only in memory: Android can close the app
  right then. Never say "Alarms re-armed" when the sync after it failed.
- Raise the backup format when an older app would restore a file wrongly. Old formats must keep loading.
- Google backup stays off by default, and its switch stays in `noBackupFilesDir`.

## Other gotchas

- Last evening's doses never stand under today's date: the tap would mark tonight's dose.
- Menus and rows belong to one dose (`onTap` of the item, keys on the rows). Lists move while they are
  open.
- As-needed limits warn and never block. Count scheduled Taken answers by their mark time too.
  If either history can't be read, nothing is logged.
- The CSV export is not a backup. Never make it restorable.
- Everything `sync()` calls natively must be in `AlarmChannel`, not in `MainActivity`.
- `pubspec.lock` is not in git. Adding it would break the owner's next `git pull`, because of their own
  copy. Do that together with them.

- Don't remove a warning card from Today because it looks noisy. Each one is a way alarms fail silently.
- A failed load or sync must never look like "no doses", and never claim that alarms are set.

## Code map

- `lib/main.dart`: tabs, and `backgroundSync` for the sync without a screen
- `lib/services/scheduler.dart`: `sync()`, restore, undo, pause. The heart of the app
- `lib/services/alarm_bridge.dart`, `backup_bridge.dart`: calls into Kotlin
- `lib/services/backup_format.dart`, `backup_service.dart`: the backup file, and when it is written
- `lib/data/database.dart`, `lib/models/medication.dart`: SQLite, `Medication`, `Dose`, as-needed logs
- `lib/ui/`: one file per page
- `android/app/src/main/kotlin/dev/susiee/dosekeeper/`
  - `AlarmScheduler`: arming, the restart registry. `AlarmReceiver` → `AlarmService` → `AlarmActivity`:
    the ring
  - `RingingDoseStore`: what is ringing now. `DeviceStorage`: storage readable before the unlock
  - `BootReceiver`, `BackgroundSync`: restart, clock changes, sync with the app closed
  - `AlarmChannel`: calls that sync needs. `MainActivity`: the rest
  - `OutstandingNotifier`: missed-dose notification. `NextDoseWidget`: the widget
  - `BackupStore`, `GoogleBackupAgent`: backup folder, Google backup. `SnoozePrefs`: alarm settings

## Build and test

Flutter is in `~/development/flutter/bin`. No Android Studio.

```bash
flutter pub get
flutter analyze
TZ=Europe/Warsaw flutter test
TZ=America/Nuuk flutter test test/dst_test.dart
flutter build apk --debug        # also makes android/gradlew, which isn't in git
(cd android && JAVA_HOME=/usr/lib/jvm/java-17-openjdk ./gradlew :app:testDebugUnitTest)
```

- The Kotlin tests need Java 17. The PC's default Java fails.
- Anything with logic gets a test. Passing tests don't prove that the phone rings: battery managers are
  the real problem, and the owner's phone runs ColorOS, one of the worst. A change to alarms needs a test
  on the real phone, not just an emulator. Say what was not tried there.
- Comments in the alarm layer say **why**. Keep them, or someone will tidy the reliability away.

## Git and PRs

- `dev` is the default branch. Branch off `origin/dev` as `<kind>/<short-description>`; every PR goes
  into `dev`. `master` is prod: a release is a PR from `dev` into it. Direct pushes to both are blocked,
  for the owner too.
- CI (`build-and-test`) must pass. Also wait for OpenBot's "## Change review" to say OK TO MERGE
  for the latest commit ("on hold" is not a review).
  Comment `@openbotgit` after each later push. Fix real findings first.
- Wait for CodeRabbit too while it has reviews left. When it is out (limit reached, rate limited, crashed, or it skipped the PR),
  OpenBot's review is enough: don't wait for CodeRabbit to come back.
- Merge with a merge commit, delete the branch, and check CI on `dev`.
- Never tag `v*.*.*` for a test build: that publishes a stable release. Read `docs/releases.md` first.

## The owner's decisions, don't "fix" them

- No profiles, cloud sync, SMS or email, or anything else that needs a network or an account. Free, open
  source, MIT.
- No required reviewers, CODEOWNERS or deploy stages. One person runs this.
- Don't propose rewriting git history because of old personal details in it.
- No Taken button on the widget. Taken/Skip on the missed-dose notification only for a single dose.
- Doses follow the clock on the wall, also after a flight.
- "But nobody came..." on the Info page is a joke and stays.
