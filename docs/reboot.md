# Restarts, a locked phone, and syncing with the app closed

Read this before you touch `BootReceiver`, `DeviceStorage`, `BackgroundSync`,
`AlarmScheduler.rearmAll` or the receivers in the manifest.

## After a restart

Android deletes every alarm when the phone restarts. `BootReceiver` arms them again from native
records, without Dart:

- **The registry** (`dosekeeper_armed_alarms`): every armed alarm, written when it is armed and
  removed when it is cancelled or fires. Both are `commit()`. A late write either lost a snooze
  or rang a dose that was already taken.
- **`RingingDoseStore`**: doses that were ringing when the phone went off or the app was updated.
  They have fired, so they are no longer in the registry, and Android doesn't restart the service.

The rules in `rearmAll`:

- A dose whose time passed while the phone was off rings 10 seconds later, if it is still inside
  its 2 hours.
- **Set again, the same ring never comes later while its time is still ahead** (in `AlarmScheduler.schedule`,
  so for a sync too). A restart message asks for 10 seconds from then for a dose that is late or due before
  that. Any app can send us some of those messages, and with one every few seconds no dose ever rang. A
  snooze or a new time is another ring, and does move it.
  - Android sets no alarm less than 5 seconds ahead. Set again for the same time in its last seconds, an
    alarm still came 5 seconds later each time. So then it only gets the new name and dosage, and a spare is
    set next to it (`FIRE_SPARE`). After a restart the first one is gone, and the spare rings, up to 5 seconds
    late. If both go off, the second finds a dose that already rings, or was answered. `disarm` cancels both,
    and a snooze or a new time takes the spare away. The second alarm 3 minutes later is another one, see
    [alarms.md](alarms.md#the-second-alarm).
- It keeps its own ring start. A second restart must not give it a new 2 hours.
- A snooze is armed at its own end, not early, and its 2 hours count from there.
- A snooze that was already answered, or is over its 2 hours, is not armed (`suppressSnooze`).
  The same check runs again when the alarm arrives and in the service, since an answer can come
  in between.
- A dose this process still rings is skipped: `BOOT_COMPLETED` comes after `LOCKED_BOOT_COMPLETED`.
- **A dose whose alarm is on its way to the app at that very moment is set once more, on purpose.**
  `rearmAll` can't tell that alarm from one that is lost, and a lost one is a silent dose. So both
  arrive, and the ring sorts it out: see "An alarm can arrive late, or twice" in [alarms.md](alarms.md).

The actions in `BootReceiver.onReceive` and in the manifest must match. The receiver is exported,
so it ignores any other action. Any app can still send the two `QUICKBOOT_POWERON` ones, our own
`DAILY_SYNC`, and before Android 12 the one about exact alarms. Android protects the rest. So nothing
there may put off or drop a ring. Don't set it to `exported="false"` for that: it would hear only Android
itself then, and we can't see who sends `QUICKBOOT_POWERON` on the phones that have it. Those could stay
silent after a restart.

- **ColorOS** (the owner's phone) sends these broadcasts only to apps that may auto-launch. The
  README tells users to allow it. `BootReceiver` saves Android's `BOOT_COUNT` when it has run,
  and Today warns if a restart went by without it.
- **Android 12:** when "Alarms & reminders" is granted again, the registry is armed again. It is
  not a restart, so the boot count stays as it is.
- **Force-stop can't be fixed.** Android deletes the alarms of a force-stopped app until it is
  opened again. From Android 15 on, that sends both restart broadcasts, so a dose that was ringing
  rings again.

## Before the first unlock (Direct Boot)

With a PIN set, normal storage can't be read until the first unlock. A phone that restarted at
night would ring nothing. So:

- `BootReceiver`, `AlarmReceiver`, `AlarmService` and `AlarmActivity` are `directBootAware`.
  `MainActivity`, the missed-dose receivers and the widget are not.
- **Every preferences file of the alarm path goes through `DeviceStorage.prefs`,** which keeps it
  in device-protected storage. A plain `getSharedPreferences` there fails on a locked phone.
- **Only what ringing needs may be in there,** because it can be read before the unlock: dose ids,
  times, medicine name and dosage, answers, snooze length, louder switch. Never notes, schedules,
  history, the database or the backup folder.
- The first use after an unlock moves the old files over, all of them together. A move copies
  over what is there, so a later move would overwrite newer answers.
  - If a move fails, the old file is deleted, and the next sync writes the alarms again.
  - The exception is `dosekeeper_native`: it can hold a Taken that isn't in the database yet. Its
    old copy is kept, and that is why answers and fired times are read from **both** copies.
- Taken and Snooze work while locked. The database gets them at the first sync after the unlock:
  `BackgroundSync.request` does nothing while locked.
- While locked, the sound comes from Settings' alarm address, which Android keeps in device
  storage, with the chosen ringtone as the backup. Unlocked it is the other way round.

## Sync with the app closed

`BackgroundSync` starts Flutter without a screen and runs `backgroundSync` in `main.dart`, which is
the same `DoseScheduler.sync()`. It runs:

- 3 seconds after a dose alarm fires
- after a restart or an app update
- when the time or the time zone changes (doses move to the new clock through the orphan clean-up)
- when exact alarms are allowed again
- once a day as a safety net (inexact, so that it doesn't show up as the user's next alarm)

Keep these:

- **A firing alarm must not re-arm the daily net.** Its sync can die with the process, and a daily
  medicine would then push the net back forever.
- The calls that sync needs are in `AlarmChannel`, which works without an activity. A new native
  call used by `sync()` goes there, not in `MainActivity`.
- An engine that was replaced gets "superseded" and must not reach `AlarmChannel`: it could undo
  the alarms of the newer run.
- `running` must become false on every way out, or no sync ever starts again. A run is stopped
  after 60 seconds, and a broadcast is released after 9.
- Don't close the database there. The app and the background sync share one connection.
- It doesn't write a backup. See [data.md](data.md).

**Back on the first page leaves the app in the background** (`popSystemNavigator`). Closing the app
cut the sync short, and a medicine resumed just before had no alarm that evening.
