# Alarms: arming, ringing, answering

Read this before you touch `scheduler.dart`, `AlarmScheduler`, `AlarmReceiver`, `AlarmService`,
`AlarmActivity`, `RingingDoseStore`, `OutstandingNotifier` or `AlarmChannel`. What happens after
a restart, and with the app closed, is in [reboot.md](reboot.md).

When in doubt, every rule here leans the same way: **a dose that rings once too often is
annoying, a dose that stays silent is the failure this app exists to prevent.** The one
exception: never ring a dose that was already taken, because that can cause a double dose.

## The path of one dose

1. `DoseScheduler.sync()` (Dart) writes the coming doses to the database and arms each one. Those of the next
   2 days get [a second alarm](#the-second-alarm) too.
2. `AlarmReceiver` gets the alarm, records that it fired, and starts `AlarmService`.
3. `AlarmService` rings in the foreground. Its notification opens `AlarmActivity` over the lock screen.
4. Taken or Snooze is saved natively. The next sync writes it to the database.

Every dose has its own database id, and that id is also the id of its alarms. Doses due at the
same minute have their own alarms but share one screen, and Taken/Snooze there applies to all
that are listed.

## Arming (Dart)

- **`setAlarmClock()` only.** It is the one alarm API that Android treats as a real alarm clock:
  it works in Doze and App Standby and shows in the status bar. Not `setExact`, not WorkManager.
- **The rules live in Dart, once.** The background sync runs the same `sync()`. Don't port it to
  Kotlin: two copies would drift apart.
- **`DoseScheduler.horizon` is 8 days.** It must stay longer than any gap between syncs. Over a
  week means a weekly medicine's next dose is armed when the last one fires, and doesn't depend
  on the inexact daily safety net. Android allows 500 alarms per app. With the second alarms that is
  enough for 49 doses a day.
- **Build a time from date parts** (`DoseScheduler.slot`), never by adding a `Duration` to
  midnight. When the clocks change, 24 hours later is an hour off, and a dose an hour off its
  slot is deleted as an orphan. `Medication.coversSlot` compares instants for the same reason,
  and also looks at the day before (in Nuuk the skipped hour starts at 23:00).
- **One failure must not stop the others.**
  - `sync()` catches and logs every step before arming, arms, and only then throws the first
    error so that Today shows it. A full disk used to stop every sync before it armed anything.
  - `AlarmScheduler.schedule` returns `false` when Android refuses (for example at the limit of
    500). Thrown on, it stopped all later doses and the re-arm after a restart.
  - `unarmedAlarms` and `uncancelledOrphans` are counted and shown on Today with a Retry. A
    refused alarm never rings, so it may never be silent about it.
- **Orphans.** A pending dose whose time or day was edited away is cancelled first and deleted
  after that (`_reconcileOrphanedDoses`). Without it, such a dose kept ringing with no trace in
  the editor. The order matters:
  - The row goes only after the cancel worked. If the cancel failed, the row stays for a retry
    and must not be armed again.
  - The answers are read once more after the cancels, and `deleteDoseIfPending` deletes only
    what is still pending. An answer given in that moment survives.
  - Read upcoming pending rows once (`pendingDoseRowsBetween`), then overdue rows, then medicines.
    A restore between reads can leave old doses to cancel, but never new doses compared with
    old medicines. That would cancel the new alarms too.
  - A move keeps the dose id. Check the original time before cancelling and in the delete itself.
    If a time was edited away while this sync ran, save a retry before cancelling. A second
    sync can move the same dose during cancellation, and Android may close the first sync
    right there. The retry follows the id if it moved and is ignored if it was deleted or
    answered. If saving the retry fails, keep the old alarm and show the warning.
  - Answered doses, and doses already missed, are never deleted. They are history. The one exception:
    unanswered doses that came due during the current pause (see [screens.md](screens.md)).
- **After arming, sync looks once more** and cancels the alarm of a dose that was answered,
  paused, edited or deleted while it ran. Nothing else would ever cancel that one.
- **Late doses.** A dose that came due within the last 2 hours and never rang is armed 10 seconds
  out, with `ringStart` set to its real time. This covers a medicine added just after its time,
  and a flight east. The next sync asks for another 10 seconds, but the first time stays (see
  [reboot.md](reboot.md)).
  - Slots are made from yesterday on. Today's go back up to 12 hours; unanswered ones over 2 hours old only show as
    missed. Yesterday's must still be inside the 2 hours: a jump from 22:30 to 00:30 turns last night's
    23:30 dose into an orphan, and its replacement is in the past.
  - **Double-dose guard:** an answered dose that no longer fits the schedule (time edited, or a
    new time zone) is the same dose under its old time. Each one, up to 12 hours either side of
    now, holds back the one past slot nearest to it. A time added in the same edit still rings, with one
    exception (see below).
    If that slot already has a dose of its own, it also holds back the nearest earlier one without a dose: 08:00 is
    taken and 08:30 still open, then an hour east. Without that, 08:00 rings again. **Every sync must get this right,
    not just the first:** nothing stores that a slot was held back.
  - **The exception is a dose that the clock jumped over on a flight east** (`jumpedOver`): one that is past now,
    but under its old time is still ahead. The nearest slot can be the wrong one. 22:00 was taken, and in the
    morning the clock jumped from 07:30 to 08:30. That evening was too old to be made again, so its answer held
    back the 08:00 dose, which nobody had taken.
    - How far the clock jumped is stored nowhere. The last dose shows it, because doses are made for whole days.
      Every dose from 12 hours ago on must then be the schedule moved by just as much, with none missing.
    - Other things can look the same, so these don't count: the phone would come from a zone further behind than
      UTC-10 (it was a flight west, from Asia to America), all times may have been moved past midnight (10:00 and
      22:00 made 13:00 and 01:00) or from morning to evening (07:00 and 09:00 made 20:00 and 22:00), or a dose within
      2 hours of it on the new clock was taken.
    - Don't make this less strict: a dose already taken would ring again.
    - Doses of the new clock hide the jump. So a medicine with such an answered dose gets all its new ones in one
      statement, or a sync cut off halfway loses one.
  - **Keep old alarms until their replacements are saved** (`unsaved`). Even without a recent answer, a flight
    east or west can leave every old time off schedule. If a replacement is missing, insert the new times for
    that medicine in one statement. Still try the other medicines. Ordinary single inserts go first because
    they need less space.
    - Insert and move in one transaction, leaving the slots for open doses free. Saving either half
      alone hides the jump. A snoozed dose would then get a second dose beside it on retry.
    - If either step fails, cleanup leaves the old alarms alone, including second alarms and those restored
      at restart.
    - A new day beyond the last stored day doesn't keep a removed time ringing if the remaining slots are
      already there. If all slots fall beyond that day, keep the old alarm until the save works. A flight
      west can move the only weekly alarm back across midnight.
    - A time removed *and* another added can look like a flight. If saving fails, the removed time can ring
      until a sync succeeds.
    - This only preserves alarms already set. It can't extend them past the saved schedule on a full phone.
  - **A dose that came due before a flight east and is still open is moved to its new time** (`saveDoseChanges`), with
    the same id. It used to stay under its old time, and a second one was made beside it. So a snoozed dose rang again
    10 seconds after the jump, and once more after Taken, when its snooze ended. One that was ringing rang on after
    Taken. Cleanup leaves its alarms alone because the one set at restart can be its only ring.
  - `scheduleDose` answers "armed" without arming when the dose has a fired record that isn't
    stored yet and its time (`ringStart`) has passed, or a dose ringing during a sync would ring twice.
- **`ringAgain`** is the way past that guard. A dose may need to ring again after Undo,
  "Not taken yet", a resume or a move during cancellation. If Android refuses, transfer its id
  from `_ringAgain` to `alarm_retries` in SQLite so the next background run can try again.
  Only retry pending doses still on the schedule and within the arming window. Clear the retry
  after a successful arm. If saving fails, keep the in-memory retry and report the failure.
  If a snooze is still in effect, Android arms the retry at the saved snooze deadline.
  This keeps a newer snooze intact and restores a missing alarm after Undo. The saved
  deadline alone doesn't prove the alarm exists. Android can close the app after Taken
  cancels the alarms and before it clears the snooze record.
  Don't solve this by storing the ring times before arming: that drops the guard for a dose that
  rings during that very sync. A restore doesn't use it: `_ringAgain` is lost if the app closes, so
  its late doses come back as "has not rung yet" (see [data.md](data.md)).
- **Known and left alone:**
  - After a flight, a dose already taken can come back at the new zone's same clock time. Doses follow the
    clock on the wall, and that is on purpose. A phone near a border, going back and forth between two zones, can
    ring one twice.
  - This can also happen **after landing** on a full phone. An hour west, the old 10:00 alarm rings at
    09:00. If you mark it Taken and free space at 09:30, Retry can still set the new 10:00 alarm. The
    answer only holds back past slots. Silencing an upcoming one could suppress a different dose.
  - The doses don't always show one clear flight east. Then only the double-dose guard decides, and a dose that was
    jumped over can stay silent:
    - a stopover (a second time zone within a day)
    - more than 12 hours ahead (America to Asia), which looks like all times changed to later ones
    - summer time starts or ends in one of the two zones, from 12 hours before the flight to about 8 days after it
    - the medicine's times were changed within about a day before the flight
    - an older dose, taken or rung, now stands at exactly its time (every 6 hours, and a flight 6 hours east)
    - doses spread evenly over day and night, one of them near midnight (00:00, 08:00 and 16:00), and a long flight

    An open dose isn't moved then either, so it can ring twice.
  - With 08:00 and 09:30 doses, a jump from 08:45 to 09:45 can ring 08:00 again after Taken or Skip.
  - After a flight, a dose already taken can be listed as missed at the new zone's clock time.
  - A time added in an edit can be skipped for that day, if it has already passed and the same edit moved a dose
    already taken: 08:00 and 08:30 are taken, and at 08:50 the 08:30 becomes 09:00 and 07:30 is added. That looks
    like 08:00 taken before a flight, and nothing stores which it was. Ringing here would ring that one again too.
  - If a sync has already replaced a dose when Today tries to save Taken or Skip, the tap fails visibly.
    It never transfers to the replacement. If the tap wins the race, the old row keeps the answer, but
    a replacement already made by that sync can still ring.
  - Android closes the app in the middle of that sync, with the new doses saved and the old alarms not yet cancelled:
    if an old one rings before the next sync, that dose rings twice.

## Did it ring? `fired_at`

`AlarmReceiver` writes `fired_at_<dose id>` before anything else that can fail. This is how a
missed dose can be told apart: if it is still missing after a sync, Android never delivered the
alarm, and Today and History say "alarm may not have rung". With it, the alarm arrived and was probably ignored. It is written before
the sound starts, so it doesn't prove that anyone could hear it. If the user heard nothing, look at the
sound in `AlarmService` too. An alarm that is dropped (see below) leaves no record.

- The native record stays until SQLite has the time (`readFiredEvents`, then `ackFiredEvent`).
- Both copies of the preferences are read (see [reboot.md](reboot.md)). If they differ, the
  earlier time is stored first.
- The first ring counts. A snooze or a restart before the first unlock keeps that time. Only a restore
  leaves it out, for a dose that rings again.
- **A ring of a dose that was deleted** (a restore, a changed schedule) is cancelled once more. The old
  alarm can ring before its cancel, if the app was closed in between, and in doubt it rings even after
  it. It then came back at every restart until its 2 hours were over, because no sync knew its id.
  - An id higher than any this database has used is left alone (`doseWasDeleted`). Android starts a
    new file when the database is damaged, and then the old alarms are all the user has left. Every
    sync uses up ids, so theirs are higher, unless the old file broke in about its first week.

## An alarm can arrive late, or twice

Android sends an alarm on time, but can hand it to the app much later: 20 seconds were seen after a
restart, and 36 with 30 more apps. An alarm that was sent can't be cancelled or changed any more.

- Up to Android 13 all apps wait in one line, so one slow app holds up everybody's alarms.
- From 14 on that takes about four slow apps at once, or this app itself: Android holds its next
  broadcast until `goAsync()` in `BootReceiver` is done (up to 9 seconds).

What the app does about it:

- **Twice.** A restart or a sync in that gap can't see the alarm, and sets the dose again. Leave that as
  it is: not setting it again would risk a silent dose. One in the last seconds before the alarm sets a spare
  on purpose (see [reboot.md](reboot.md)). When the second alarm comes, the dose already
  rings, and `AlarmService` lets its sound go on. In any other case the sound starts: for another dose,
  after the app was killed, or when the player broke. The alarm that ends a snooze is different: it starts
  the sound only if there is no player yet.
- **Answered in that gap.** `AlarmReceiver` drops an alarm if the dose was answered or cancelled after it
  went off (`answeredOnItsWay`). That is no ring: no `fired_at`, and no `forget`, because the registry
  can hold the snooze that replaced it. `AlarmService` looks once more, for a tap in between.
- **What the answer is compared with** is `armedAt` in the alarm: the time it was set for, or an older
  answer's time if that is later. Without the second part, an Undo after the clock was set back would
  stay silent. Never check only whether there is an answer: a snooze leaves one too, and its own alarm
  must ring. An alarm without `armedAt` was set by an older version of the app, and rings.
- Known and left alone: the Android 12 backup notification starts its sound over when an alarm comes
  twice, as Android 12 does on every update. Don't stop that with `setOnlyAlertOnce`: Android then turns
  the sound off.
- Known and left alone: another app that sends restart messages all the time holds up the line too, because
  each one makes the app sync (about 0.4 seconds). With 3 a second, Android 9 fell behind by half a minute
  each minute, and a dose came that much later. Android 12 kept up, and 16 lets alarms go first.

### The second alarm

From Android 14 on, an alarm is lost if the app's process hasn't reported to Android 10 seconds after its start.
Up to 13, Android starts the app again. But an app that hangs for over a minute while it loads can lose the alarm
there too. So `AlarmScheduler.schedule` sets a second alarm (`FIRE_AGAIN`) 3 minutes after the first, for every
dose and snooze of the next 2 days. Tried on emulators on 2026-12-24. The app was held still when Android started
it for the dose:

| Held still | Android | Without the second alarm | With it |
|---|---|---|---|
| for 12 seconds, before it reported | 14, 15, 16 | **20 of 20 silent** | 24 of 24 rang, 3 minutes late |
| | 9, 12, 13 | 10 of 10 rang, 10 seconds late | the same |
| for 75 seconds, while it loaded | 9, 12 | **4 of 4 silent** | 4 of 4 rang, 3 minutes late |
| for 20 seconds, while it loaded | 14, 16 | 5 of 5 rang, 20 seconds late | the same |
| for 12 seconds, while it loaded, without the battery exemption | 12, 13 | 7 of 7 only the backup notification | 10 of 10 rang, 3 minutes late |
| for 12 seconds, then for 8 at the second alarm | 16 | | 4 of 4 rang, 3 minutes late |
| for 12 seconds both times | 16 | | **4 of 4 silent** |
| not at all | 9, 12, 16 | 6 of 6 rang on time | the same |

- **A dose that rings by then rings on.** Whatever cancels the first alarm cancels the second one too (`disarm`), so
  it can't ring after an answer, and no wrong time stays on the lock screen. If it is on its way already,
  `answeredOnItsWay` drops it: it carries the first one's `armedAt`.
- **Moved, or another time zone, after the first alarm got lost:** the second one would ring at the old time, so the
  next sync cancels it (`_reconcileOrphanedDoses`). **Only that one, never the first.** If the phone was off during
  a flight east, the restart sets the first one again, and that is the only ring this dose gets: in the new time
  zone its time is long over. Tried on Android 9, 12 and 16: with both cancelled this dose stayed silent, 5 of 5.
  With only the second one cancelled it rang, 5 of 5. A dose that rang keeps both, for its snooze. The sync can
  hear of that ring too late, so the native side checks it again (`cancelSecondAlarm` in `AlarmChannel`).
  It also checks for a snooze because another sync may already have saved and cleared the ring event.
- **A dose that rings on the backup notification** (`notifyInstead`) rings in the service from the second alarm on.
  Then it comes off the notification (`refreshRinging`). Without that step, two sounds played at once on Android 13.
- **Not at the same moment.** If the app is still too slow, both are gone.
- **Not sooner than 3 minutes.** After two crashes within 2 minutes, Android starts the app for no alarm any more
  until the user opens it or the phone restarts. So two alarms close together could turn one bad moment into silent
  days. Tried with an app that crashes at both alarms of a dose: a minute apart, the next medicine stayed silent, and
  3 minutes apart it rang. Android's 2 minutes don't count deep sleep, so on a sleeping phone two real crashes can
  still do that, whatever the delay is.
- **Only 2 days,** because of the 500. Normally there is a sync every day. If that one gets lost, a weekly dose
  can have only its first alarm.
- If Android refuses the second alarm, that is only logged. The first one counts. Android 12 does that when
  "Alarms & reminders" is off.
- While a dose rings, the lock screen and the status bar show an alarm 3 minutes after it. The answer removes it.
- **Known, not solved:** an app that is too slow both times stays silent. Only a sync or a restart within the 2 hours
  sets that dose again. Nobody knows how often a real phone is that slow.

### Tried and left out: the fast line

Up to Android 13 there is a second, much shorter line, for a broadcast with `Intent.FLAG_RECEIVER_FOREGROUND`.
`setAlarmClock` doesn't set that flag by itself (source of 9, 12 and 16). Measured on emulators on 2026-12-24,
in seconds late, median and longest:

| | Tries (without + with) | Without the flag | With it |
|---|---|---|---|
| Android 9, after a restart | 13 + 12 | 4.4, up to 7.3 | 0.4, up to 0.6 |
| Android 12, after a restart | 13 + 13 | 5.2, up to 20.5 | 0.1, up to 0.3 |
| Android 9, with 30 more apps | 14 + 15 | 21.9, up to 25.1 | 0.6, up to 1.6 |
| Android 12, with 30 more apps | 13 + 14 | 21.8, up to 36.3 | 0.1, up to 0.2 |
| Android 16, after a restart | 12 + 12 | 0.4, up to 3.2 | 0.2, up to 1.3 |
| Any other dose, app closed | 18 + 18 | 0.2, up to 0.4 | 0.2, up to 0.7 |
| **App needs 12 seconds to start**, 9 and 12 | 26 + 26 | 10 to 13, all rang | **all silent** |

The last row decides it. In the fast line an app gets 10 seconds instead of 60, and its start counts. After
that Android closes the app and drops the alarm. Only a sync or a restart within the 2 hours sets it again. So
the flag wins some seconds after a restart, and can make any dose on any day silent.

- The emulators needed 1.6 seconds at most to start the app and hand over the alarm. A slow or busy phone
  wasn't tried, and neither was Android 13.
- The flag only on alarms set after a restart: the same risk, just when the phone is slowest.
- A service started straight from the alarm doesn't wait in line. But Android gives up on it too if the app's
  process hasn't reported after 10 seconds (from its source, not tried).
- **From Android 14 on this hole is there without the flag too.** That is what the second alarm is for.

## Ringing (native)

- **`AlarmReceiver` does almost nothing**, though it has 60 seconds. No `goAsync()` there: Android
  holds the app's next broadcast until this one is done, and a second dose at the same minute
  rang 3 seconds late. The sync it asks for waits 3 seconds, so the ring comes first.
- **The order in `recordFired`:** the fired record, clear the old "answered" mark, save to
  `RingingDoseStore`, and only then take the dose out of the restart registry. That last step
  happens only if the two before it reached the disk. Otherwise a restart finds the dose in
  neither place. The ring itself never waits for storage.
- **`AlarmService`**
  - Plays on the **alarm** stream (heard on silent), turns that up if it is at zero, loops,
    vibrates and holds a wake lock.
  - Vibration uses `USAGE_ALARM`. Battery Saver drops vibration without it.
  - The notification is `FOREGROUND_SERVICE_IMMEDIATE`. Without that, Android 12+ shows it, and
    the alarm screen with it, 10 seconds late.
  - **Android 16 and up:** give the ringing notification its own group when posting it. Even on
    different channels, the alarm and a missed-dose notice can land in the same automatic group.
    Android 16 [marks the new member silent](https://android.googlesource.com/platform/frameworks/base/+/refs/heads/android16-release/services/core/java/com/android/server/notification/NotificationManagerService.java#7466)
    before [SystemUI decides whether to open the alarm screen](https://android.googlesource.com/platform/frameworks/base/+/refs/heads/android16-release/packages/SystemUI/src/com/android/systemui/statusbar/notification/interruption/FullScreenIntentDecisionProvider.kt#159).
    The service still plays its own sound. Explicit grouping keeps the initial post out of that
    decision. Android can regroup it later. Never dismiss the missed-dose notice to make room.
  - **Every `ACTION_RING` must call `startForeground`, also when nothing is left to ring.** Android closes the
    app otherwise. That happened when a snooze was answered in the split second before it rang. Such a start
    now shows a notification without a sound or a screen, and it goes away with the service (`showQuietly`).
    `ACTION_STOP` doesn't need it: that one is a plain `startService`.
  - `START_REDELIVER_INTENT` brings back only the last dose, so the full list of ringing doses
    is on disk in `RingingDoseStore`, and the service reads it on every start.
  - Free the old player, vibration and wake lock before every new ring, and also when `stop()`
    throws. Three doses at once made three players, and Taken stopped only one: the user had
    to kill the app.
  - "Gradually louder" is off by default. An alarm is at full volume unless the user chose
    otherwise. It scales the player only, never the alarm stream, and its timer
    stops together with the player. The Android 12 backup notification can't do it.
- **`RingingDoseStore`**
  - A dose leaves it when it is answered, or 2 hours after it was due (or after its snooze
    ended). An old entry left by a killed app must not show up on the next dose's screen.
  - An unknown ring time (0) is never treated as answered or missed: it rings.
  - A redelivered ring rings even if the store lost it.
  - An entry there doesn't mean the service is running. `cancelFallback` starts the service to
    stop it only when this process rings the dose, because starting it from the background throws.
- **`AlarmActivity`**
  - It is native, not Flutter, so that it appears at once in an app that wasn't running.
  - Back does nothing, on purpose. On Android 16 a back swipe still closed it while the sound
    went on. `enableOnBackInvokedCallback="false"` in the manifest prevents that.
  - With the app open and the phone unlocked, Android shows a notification instead of the
    screen. That is normal.
- **The Android 12 backup** (`AlarmService.notifyInstead`). Without "Alarms & reminders" the alarm
  is inexact (it can be late), and Android may refuse to start the service. Android 12 and 13 also refuse it when
  the app took over 10 seconds to load and isn't exempt from battery optimisation. A notification then
  rings on its own and opens the alarm screen, which starts the service.
  - It lists **every** dose due. With one shared entry, a second dose replaced the first.
  - It has its own id (4244). Stopping the service removes whatever has the service's id (4242),
    and that took an unanswered dose with it.
  - The list is also kept in memory, because `notify()` isn't instant.

## Answers

- **`commit()`, never `apply()`,** for everything the alarm path relies on. `apply()` writes about
  100 ms later, and a kill or an empty battery in that moment loses it. `commit()` changes the
  copy in memory even when the disk write fails, so put the old value back then.
- **Save first, then stop the ring.** If saving fails, the alarm keeps ringing and says so. The
  missed-dose notification stays up with a note, and its alarm isn't cancelled.
- **A refused snooze keeps ringing,** with a message, and undoes the snoozes that did arm.
- **Answers wait natively** (`pending_action_<id>`) until the database has them:
  `readPendingActions`, write, then `ackPendingAction`. Never delete on read: a sync that dies in
  between would lose a Taken. A replay never overwrites a newer answer from Today
  (`setDoseStatus` with `at`).
  - `ackPendingAction` first finishes the cancel of a Taken or Skip. If that fails, the record stays
    for the next sync. It also clears older copies, or the next sync would replay an old answer.
  - One failed acknowledgement must not hold up the answers after it. They are stored first, or their
    doses would be armed again as pending, and only then is the error passed on.
- **Every Taken or Skip outside the alarm screen ends in `AlarmScheduler.cancel`.** It stops the alarm, the
  ring, the backup notification, and takes the dose off an open alarm screen. Without the last
  one, Snooze on a forgotten screen rang doses again that were already taken. It returns false when
  something couldn't be saved, so that Today can warn and the next sync tries again.
- **The alarm screen itself doesn't call `cancel`.** Taken uses `disarm` and `AlarmService.stop`, Snooze
  only `stop`. `cancel` after a Snooze would remove the alarm it has just set, and its restart
  record. Dart never re-arms a snooze, so that dose would stay silent.
- **Taken on the alarm screen also clears that dose's own missed-dose notification**
  (`clearIfOnlyFor`). Left up, its Skip button would overwrite the answer.
- **The failed-save note on the missed-dose notification** (`showSaveFailed`) keeps the old swipe
  limit, so a swipe never discards a dose that wasn't listed. If a newer notification covers several
  doses, it gets no buttons.
- **`dosekeeper_answered_doses`** remembers answers for 2 days, for an alarm screen that Android
  rebuilds from its first intent after killing it. An older rebuilt screen closes itself. The
  mark is cleared each time the dose fires or rings, so it can't hide a ringing dose. For the screen
  only its presence counts, not its time: the clock can be set back between the ring and the answer.
  `AlarmReceiver` compares its time with the alarm's `armedAt`, `RingingDoseStore` with the ring's start.
- **In Dart, use `DoseScheduler.silence`,** not `AlarmBridge.cancelDose` alone: it also tells the
  widget. Turn the alarm off before anything else, because the app can be gone a moment later.
- **Undo** puts a dose back to pending only if nothing newer answered it (`revertDoseToPending`).
  The sync then arms it again.
- **Deleting a medicine** writes the delete first and cancels after that. The other way round, a
  failed write would have silenced a snooze for a medicine that is still there.

## Snooze

- Snooze is native. The dose stays pending. Sync asks Android which snoozes are still ahead,
  including any past the original dose's 2 hours. For a pending dose, `refreshSnooze` updates
  the name and dosage on existing alarms (second and spare too) and the restart record.
  It never sets an alarm. Only a retry can restore a missing snooze during sync (see `ringAgain`).
- `ringStart` / `triggerAt` stays the dose's own time. `snoozedUntil` is the end of the snooze,
  and `armedAt` is when the alarm is set to go off.
- The 2 hours count from the dose, or from the end of the snooze if that is later. Five snoozes
  of 30 minutes used to drop the dose in the middle of a ring.
- A `SNOOZE` record hides the old ring only until `pending_action_snooze_until_<id>`. A record
  without that time never hides anything.
- A newer snooze replaces the older ring in the store, never the other way round.
- The end of a snooze travels along everywhere: alarm, service, screen, backup notification, store.
- Known and left alone: a snooze still rings after its time was removed from the medicine. Today still
  lists that dose, so it is still owed.
- The length (5, 10, 15 or 30 minutes) and "gradually louder" are in native preferences, because
  Dart may not be running when the alarm rings.

## Missed doses

- After 2 hours a pending dose counts as missed. That number is in two places that must match:
  `Dose.missedAfter` in Dart and `AlarmScheduler.LATE_RING_WINDOW_MS` in Kotlin.
- "Missed" is worked out when needed. It is never stored in the database.
- The missed-dose notification (id 4243, no sound) is worked out at the end of every sync, but not
  after a failed step: it could then list a dose that was just answered.
  - A swipe discards only the doses that were already missed when it was shown (`shownAt`). They
    stay missed in the history. A dose missed later brings it back.
  - Taken/Skip buttons only when it is about exactly one dose. One tap for several is too easy to
    get wrong.
  - Each dose shows its day and time, even today. The notification can stay up past midnight,
    when yesterday's 09:00 could be mistaken for today's.
  - It leaves out deleted, paused and as-needed medicines, and what was already missed at a resume.
  - Known gap: nothing runs at the exact moment the 2 hours are over. It appears at the next sync
    (an alarm, the daily safety net, or opening the app).
  - A dose added later for a time that was already overdue when the user swiped doesn't notify.
    Today still lists it. That is on purpose.

## Warnings on Today

Each one stands for a way that alarms fail without a sound. Don't remove one because it looks
noisy: notifications off, full-screen alarms off, the "Medication alarms" channel off or below
HIGH, the app not started after a restart, alarms refused or not cancelled, exact alarms off,
battery optimisation on, battery at 20% or less and unplugged, backups off or failed.

- `POST_NOTIFICATIONS` must be asked for at runtime (Android 13+). Without it the sound plays but
  the alarm screen never appears. The app-wide notification switch is checked on every Android
  version, also before 13.
- An unknown battery level counts as fine. A warning that is wrong teaches people to ignore the
  right ones.
