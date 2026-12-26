# Testing on emulators and the phone

`flutter test` and the Kotlin tests can't show what a phone maker's battery manager does. The real
bugs in this app were found by reading a phone's database and its list of armed alarms.

## Rules

- **Never uninstall, clear or `flutter run` / `flutter install` on the phone.** See `AGENTS.md`.
- Anything that wipes, uninstalls or fakes goes on an emulator. Run `adb devices -l` first and put
  `-s <serial>` on **every** command. The serial depends on the order they were started in.
- Undo every fake in the same block of commands, and check that the undo ran.

## Look at what really happened

Works on debug builds. The output is health data: never put it in the repo, a PR or an issue.

```bash
# Which alarms are armed? Compare with what should be armed. Doses of the next 2 days have a second one (FIRE_AGAIN).
adb -s <serial> shell dumpsys alarm | grep dev.susiee.dosekeeper

# Every dose: when it was due, its status, when it was answered, when it rang.
adb -s <serial> exec-out run-as dev.susiee.dosekeeper cat databases/dosekeeper.db > /tmp/dk.db
sqlite3 -header /tmp/dk.db "SELECT id, medication_id, status,
  datetime(scheduled_at/1000,'unixepoch','localtime') AS due,
  datetime(actioned_at/1000,'unixepoch','localtime') AS answered,
  datetime(fired_at/1000,'unixepoch','localtime') AS rang
  FROM doses ORDER BY scheduled_at;"
rm /tmp/dk.db
```

Look at `rang` (`fired_at`) before you ask the user "did it ring?":

- **It has a time:** Android delivered the alarm. That doesn't prove the sound played. If the user heard
  nothing, look for a sound problem.
- **It is empty:** the time may still wait natively, because only a sync copies it to the database. Look
  for `fired_at_<dose id>` before you say it never rang:
  `adb -s <serial> shell run-as dev.susiee.dosekeeper cat /data/user_de/0/dev.susiee.dosekeeper/shared_prefs/dosekeeper_native.xml`
  An alarm that the app drops, because its dose was answered first, records no new time. The log says so.

An alarm on ColorOS can arrive minutes late: its own alarm helper once held back a test alarm. Check the
database before you call a late ring a bug in the app.

## Emulators

- `dosekeeper-test` is for manual testing. Don't use it for automated runs. Use disposable
  GitHub Actions emulators for Android 16. `dosekeeper-a12` is for the Android 12 backup notification.
- Android 12 has no `POST_NOTIFICATIONS` permission, so there is nothing to grant there.

### A locked screen with a missed dose

1. On a disposable emulator with full-screen alarms allowed, leave one dose unanswered for over
   two hours. Sync and check that notification 4243 is showing before the next dose.
2. Press Home, close the process without force-stopping it, turn the screen off and let it lock.
   Wait for the next scheduled alarm without tapping a notification.
3. Check all three independently. `AlarmActivity` must open on its own and be on top,
   `dumpsys audio` must show a started `USAGE_ALARM` player for the app, and
   `dumpsys notification --noredact` must still list 4243 alongside 4242. Repeat without a miss.
4. On Android 16, check the timing of the automatic group. The system can add the alarm to
   one a few seconds later, so a group in the final dump alone doesn't prove the launch failed.

### Time and time zone

```bash
# remember what was set
auto_time=$(adb -s <serial> shell settings get global auto_time)
auto_zone=$(adb -s <serial> shell settings get global auto_time_zone)
zone=$(adb -s <serial> shell getprop persist.sys.timezone)

adb -s <serial> shell settings put global auto_time 0
adb -s <serial> shell settings put global auto_time_zone 0
adb -s <serial> shell cmd alarm set-time <ms>
adb -s <serial> shell cmd alarm set-timezone <zone>

# undo: zone, the PC's clock, then both switches as they were
adb -s <serial> shell cmd alarm set-timezone "$zone"
adb -s <serial> shell cmd alarm set-time "$(date +%s)000"
adb -s <serial> shell settings put global auto_time "$auto_time"
adb -s <serial> shell settings put global auto_time_zone "$auto_zone"
```

A restart puts an emulator back into the PC's time zone, and a dose can be hours late then. If it has to
restart, start it with `emulator -avd <name> -timezone <zone>`.

### Low battery

Raising the threshold in the code doesn't work: a phone on a USB cable counts as plugged in.

```bash
adb -s <serial> shell dumpsys battery unplug
adb -s <serial> shell dumpsys battery set level 15   # the card appears after a refresh
adb -s <serial> shell dumpsys battery set ac 1       # plugged in: the card goes
adb -s <serial> shell dumpsys battery reset          # always, or the fake stays until a restart
```

### Restart with a locked phone

1. Set a PIN, add a dose a few minutes ahead, `adb reboot`, and don't unlock.
2. `dumpsys user` says `RUNNING_LOCKED`, the log shows `LOCKED_BOOT_COMPLETED` and the skipped sync,
   and `dumpsys alarm` lists the same dose alarms as before. The dose rings on time.
3. Before the unlock, `run-as` can't reach normal storage. This works:
   `run-as dev.susiee.dosekeeper cat /data/user_de/0/dev.susiee.dosekeeper/shared_prefs/<file>.xml`.
   `/sdcard` doesn't exist yet, so write `uiautomator dump` to `/data/local/tmp`.
4. Unlock without a screen: `input keyevent KEYCODE_WAKEUP`, swipe up, `input text <PIN>`, Enter.
   Remove the PIN with `locksettings clear --old <PIN>`.
5. Never force-stop the app shortly before `adb reboot`, kill it instead. Android saves only up to 10 seconds
   later that it was opened again. With a restart before that, it still counts as force-stopped and stays silent.

### An alarm that arrives late

It takes a second app with receivers that sleep for 9 seconds. Send this 2 or 3 seconds before the dose:

```bash
# up to Android 13 one receiver is enough
adb -s <serial> shell am broadcast -n <app>/<receiver>
# from 14 on it takes five at once, each in its own process (android:process) that already runs
adb -s <serial> shell 'for n in 1 2 3 4 5; do am broadcast --receiver-foreground -n <app>/<receiver>$n & done; wait'
```

The alarm arrives when a receiver is done. Compare the time of "alarm fired" in the log with the dose's:
if they match, the alarm wasn't late and the try proves nothing. Right after it, the log says what the app
made of it: "ringing", "rings already" or "was answered while its alarm was on its way". The end of a snooze
writes none of these. For that, look for `state:started` with `usage=USAGE_ALARM` in
`adb -s <serial> shell dumpsys audio`.

### An app that takes long to start

On an emulator after `adb root`, with the app closed (`kill -9`, not a force-stop), some seconds before the
dose. This stops the app as soon as Android has started it for the alarm:

```bash
adb -s <serial> shell 'until p=$(pidof dev.susiee.dosekeeper); do :; done; kill -STOP $p; sleep 12; kill -CONT $p'
```

The dose must ring, 12 seconds late. If `logcat -b events` has `am_process_start_timeout`, the app was stopped
before it had reported to Android. Up to 13, Android then starts it again after 10 seconds. From 14 on it drops the
alarm, and the dose must ring 3 minutes after its time.

### Restart messages from any app

```bash
# from 15 seconds before a dose until it rings, with the app closed
while sleep 3; do adb -s <serial> shell am broadcast -n dev.susiee.dosekeeper/.BootReceiver \
  -a android.intent.action.QUICKBOOT_POWERON; done
```

The dose must ring on time. One that came due while the phone was off goes off 10 seconds after the first
message. Right after a restart Android 9 and 12 handed it over 5 to 11 seconds later still, because every other
app hears about the restart first. `dumpsys activity broadcasts` tells the two apart (`enq` and `disp`).

Less than 5 seconds between the messages is the hard case: Android moves an alarm that is set again then.
Android 9 is no good for that case, it moves the alarm back by itself. Take 12 or newer.

### A snooze answered as it ends

The alarm has reached the app, and the dose is marked taken before the ringing service starts. Hard to hit by
hand. The last step alone, on an emulator after `adb root`, for a dose that was just marked taken:

```bash
adb -s <serial> shell am start-foreground-service -n dev.susiee.dosekeeper/.AlarmService \
  -a dev.susiee.dosekeeper.RING --el doseId <id> --el triggerAt <when it was due, ms> --el snoozedUntil <now, ms>
```

Nothing may ring or open. `did not then call Service.startForeground()` in the log means that Android closed
the app.

### The Android 12 backup notification

1. `flutter build apk --debug`, then `adb -s <serial> install -r …/app-debug.apk`.
2. Open the switch and turn it off (this kills the app): `adb -s <serial> shell am start -a
   android.settings.REQUEST_SCHEDULE_EXACT_ALARM -d package:dev.susiee.dosekeeper`.
3. Add two medicines at the same minute, a few minutes ahead, and press Home. With the app open,
   Android lets the service start and the backup never shows.
4. It can ring late: the alarm is inexact (`window=` in `dumpsys alarm`). About 3 minutes late for a
   dose 4 minutes ahead in one run.
5. The log says `can't start the ringing service from the background`. The notification is in
   `adb -s <serial> shell dumpsys notification --noredact | grep android.title`.
6. No sound? Look for `mDisableNotificationEffects=true` in `dumpsys notification`. Then the emulator mutes the
   notifications of all apps, as GitHub's Android 12 one does. It isn't the app.

### Google backup

`adb -s <serial> shell bmgr backupnow dev.susiee.dosekeeper`, **with the switch on**. With it off, the
answer was always "Transport rejected package" (-1002). We read that as "the backup is empty", not
as a bug. Android doesn't document it, so that is a guess. An agent once blamed the code after
testing only with the switch off.

## Unit tests

- Kotlin tests use Robolectric. It writes `apply()` at once, so a normal test can't show that
  `apply()` was too late. See `anArmedAlarmIsOnDiskBeforeScheduleReturns` for how to do it.
- `dst_test.dart` runs in two time zones in CI. In Nuuk the skipped hour starts at 23:00.
- `sqlite3` stays on 2.x in `pubspec.yaml`: 3.x adds a download to the Android build.

## What has been seen on the real phone

Yes: a test alarm over the lock screen, two whole nights on time, Taken stops the sound, orphans
cancelled, a restore, swiping away the missed-dose notification, the low-battery card appearing.

**Not yet.** Say so if someone asks whether it works:

- Alarms after a restart: app closed, then with the phone still locked. ColorOS may not send
  `LOCKED_BOOT_COMPLETED` to an app that may not auto-launch. Open the app once after installing,
  `adb reboot`, unlock, don't open the app, and compare `dumpsys alarm`.
- One ring for an alarm that comes late or twice, and none for one that the app drops because its dose was
  answered first (seen on emulators only).
- A dose that rings on time while another app keeps sending restart messages, and a snooze answered in the
  split second before it rings (seen on emulators only).
- The second alarm, 3 minutes after a dose that stayed silent (seen on emulators only).
- A dose that the clock jumped over on a flight east, or that is still open during one (seen on emulators only).
- Sync with the app closed, and whether swiping the app away on ColorOS deletes the alarms like a
  force-stop does.
- Two doses at one minute: answer one on Today, and the open alarm screen drops it. Answer the
  other, and the screen closes and nothing rings 10 minutes later. (Not on an emulator either.)
- Taken/Skip on the missed-dose notification, and a dose missed after a swipe bringing it back.
- The alarm screen opening by itself while a different dose's missed notification is showing.
- Undo, pause, History and its export, the widget, and Back closing neither the app nor the alarm
  screen (the last two were seen on Android 12 and 16 emulators).
- "Gradually louder", also with Taken, Snooze or a second dose while it gets louder.
- The low-battery card going away on a charger, and where its button lands on ColorOS.
- The backup file in the chosen folder, and the "Backups are off" card.
- A restore that Android cuts short, and its switch to a folder just picked (seen on emulators only).
- A Google backup with the switch on (seen on an emulator only), and any Google restore.
- The Android 12 backup notification on a real Android 12 phone.
- An alarm that Android refuses. That is hard to force.
