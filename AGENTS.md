# DoseKeeper — continuation brief

Read this, then `README.md` before acting.

## What this is and why

A standalone Android medication reminder. Flutter UI + native Kotlin alarm layer.
No hardware, no account, no server, no network permission.

**Background:** this project began as `~/Projects/medicine-doser` — reverse-engineering
a commercial BLE pill dispenser (that work is complete and lives in its own public
repo, `SusieeTheLinuxUser/dosecontrol-re`). The user then discovered the dispenser's
own official app fails to fire alarms, **and they missed a real dose because of it.**
So the plan changed: abandon the hardware, build a reminder app they control.

That origin is the whole design rationale. **A medication reminder that doesn't fire
is worse than none, because the user trusted it.** Reliability is the product, not a
feature. Do not trade it away for elegance or convenience.

## Current state (2026-11-04)

2026-12-23 (`feat/history-csv`): **the History list can be saved as a CSV file** for a spreadsheet
or a doctor -- see "Export" in "Dose history" under "Implemented". No database, backup, alarm or
permission change. Seen on Android 9, 12 and 16 emulators, not on a phone yet.

2026-12-23 (`fix/dose-after-midnight`): **after midnight Today keeps last evening's doses while
they are due.** At 00:10 a 23:30 dose was nowhere in the app: Today listed the new day only, and
History leaves out what is still due. Only the alarm screen could answer it, and the one row with
that name was tonight's. See "Last evening's doses on Today" under "Implemented". Display only: no
alarm, database or backup change. Widget test only, no device test.

2026-12-23 (`feat/home-widget`): **home-screen widget with the next dose** -- see
"Home-screen widget" under "Implemented". Alarm timing, the dose log and the backup format are
unchanged. **Back at the first page leaves the app in the background** (`popSystemNavigator` in
`MainActivity`). It used to close the app, which cut the sync short: a medication resumed just
before had no alarm that evening. **On Android 16 a back swipe closed the ringing alarm screen**
while the sound went on. `enableOnBackInvokedCallback="false"` in the manifest fixes that, and
Back in the app needs it too. All seen on Android 12 and 16 emulators, not on a phone yet.

2026-12-22 (`feat/pause-medication`): **a medication can be paused and resumed** -- see
"Pause a medication" under "Implemented". DB v5, backup format 3, no native change. Also:
**a sync looks once more after arming** and cancels the alarm of a dose that was answered,
paused, edited or deleted while it ran (the "sync already running when Taken is tapped" gap
known since 2026-11-09). And **an upgrade of the database can't be cut in half any more**: in
a debug build (the phone's), opening the app right after an update could cancel the upgrade
that the background sync was running, for good. See "Database" under "Conventions". Tested
with a faked Android side of sqflite, no device test.

2026-12-22 (`feat/dose-history`): **History tab** -- see "Dose history" under
"Implemented". No database or backup change. One native change: `scheduleDose` takes
`ringAgain`, sent for a dose whose answer was taken back (Undo, "Not taken yet"). Android
answers "armed" without arming while a dose's ring is still unstored, so after a failed sync
such a dose stayed silent. Don't store the ring times before arming instead: that also drops
the guard of a dose ringing during that very sync, and it would ring twice. Widget and
Robolectric tests only, no device test.

2026-12-19: When a snooze comes due while the phone is off, AlarmScheduler.rearmAll
now uses the same two-hour window from the saved snooze deadline as RingingDoseStore.
The original dose time stays intact. A reboot retry cannot renew the window. Covered
by AlarmRegistryTest for recent and expired snoozes. Recovery disarms expired or
already answered snoozes even on a second boot broadcast. Delivery checks again
before starting the service or fallback notification. Acknowledging a current Taken
or Skip completes cancellation before clearing the action. The service rechecks a
queued snooze in case it was answered after broadcast delivery. If registry, ringing
store or answered-marker cleanup fails, the pending answer stays for another sync.
Unlocked recovery also checks retained credential storage. A newer snooze deadline
replaces the preceding ringing entry, never the reverse. A failed acknowledgement
leaves that answer queued. Sync applies later answers before reporting the error
so they cannot be re-armed as pending. Restore still stops before replacement.
Recovery, service and screen use the newest accessible action. Acknowledgement
clears superseded copies too. A replay cannot overwrite a later Today answer.
Explicit cancellation now reports failed writes so Today warns and restore retries.
No device test.

2026-12-17 (`fix/deep-hunt-dec17`, deep hunt of alarms, dose log and saved data; each
finding checked in the code first): **Today's Taken/Skip can be undone** (snackbar Undo,
`DoseScheduler.undoMark` -> `revertDoseToPending`, conditional on the status it set, so a
newer answer is never overwritten; the refresh's sync re-arms the dose) -- Skip sits next
to Taken and both turn the alarm off, so a mis-tap silenced an upcoming dose for good.
**Materialising starts from yesterday** for slots still inside the 2 h grace: a time-zone
jump east across midnight (22:30 -> 00:30) orphans last night's 23:30 alarm, and its
replacement slot (yesterday 23:30 on the new clock) was never created, so it never rang.
**A restore re-rings restored pending doses inside the grace even if they already rang**
(`sync(ringLateAgain: true)`): the restore cancels every old alarm and a backup has no
snooze deadline, so a dose snoozed at restore time went silent. **Android 12: granting
"Alarms & reminders" again re-arms from the registry** (`BootReceiver` takes
`SCHEDULE_EXACT_ALARM_PERMISSION_STATE_CHANGED`; the boot count is left alone). **A Google
restore arms the daily safety net**, so an old backup whose registry entries all expired
still gets a sync within a day without the app being opened. **Taken on the alarm screen
clears that dose's own single-dose missed notification** (`clearIfOnlyFor`), so its Skip
can't overwrite the answer. `Dose.fromRow` also returns null (a damaged row, skipped
and refused by backups) for a non-int or out-of-range `scheduled_at`/`actioned_at`/
`fired_at`, which used to throw out of every query. OpenBot + CodeRabbit rounds: **a
Taken/Skipped dose off its medication's current schedule (scheduled within 12 h either
side of now: it may have been taken early) withholds the one back-filled past slot nearest
to it** (that row is the same dose under its old time -- taken, then the time edited or the
zone jumped east -- and a fresh past slot would ring it again: double-dose risk; a time
added in the same edit is still created and rings); **Undo and restore re-ring once** a
late dose that already rang (`_ringAgain`, filled by `undoMark` and `restore`, an id kept
until its arm succeeds, so a refused one rings on Today's Retry); a failed Undo offers
Retry; the Undo snackbars set `persist: false` (Flutter 3.47 keeps an action snackbar
until dismissed, hiding later messages). Unit/Robolectric tests for each;
not on a device.

2026-12-11 (`fix/astra-hunt-dec11`): Folder backups use `consistentSnapshot` for
the actual file too, including as-needed logs and the raw dose count. Old files
that omitted logs cannot recover those entries. Restore queues old pending ids in
`restore_cancellations` inside the replacement transaction (created on first
restore). Sync cancels them after commit and retries failures. A rollback keeps
the old alarms and snoozes. Today warns about failed cancellations and checks
the app-wide notification switch even before Android 13. The Android 12 fallback
keeps snooze deadlines through the notification and alarm screen. Repeated fires
before unlock preserve the first delivery time. Native tests run in CI only.
Damaged as-needed logs block the file write and show an error. Today hides
the affected as-needed medication so incomplete history cannot bypass a limit
warning. No device testing for this change.

2026-12-10 (alarm-path audit fixes, items 1-6 of a read-only audit; PR into `dev`,
branch `fix/alarm-audit-dec10`): **Today warns when a restart's boot re-arm never ran**
(`BootReceiver` saves `Settings.Global.BOOT_COUNT` in `dosekeeper_native` after
`rearmAll`; `bootRearmStale` compares it, saving a baseline on first check; the card's Fix
opens the app details page, for ColorOS auto-launch; it stays until a restart's re-arm
runs). **A dose that came due within the 2 h grace and never rang (`fired_at` unset) is
armed 10 s out** with `ringStart` = the dose time (time-zone jump east, a med added just
after its time); `AlarmChannel`'s `hasFired` guard now compares `ringStart`. **The horizon
is 8 days** (weekly meds no longer depend on the inexact daily net). **Vibration uses
USAGE_ALARM** (API 33+ VibrationAttributes, 26-32 AudioAttributes), so Battery Saver keeps
it. **A snooze ringing over 2 h after its dose stays in the ringing set**: the snooze
deadline rides the fire intent (`EXTRA_SNOOZED_UNTIL`) into `Due.snoozedUntil` and the
store, and `isMissed` needs both it and the dose time past the grace (a reboot re-arm never
sets it, so a reboot still can't restart the grace). **`sync()` arms even when an earlier
step throws** (each pre-step caught and logged, the first error rethrown at the end so
Today still shows it). Kotlin tests ran locally this time with the cached Gradle 9.9.3
(`--offline`, `JAVA_HOME=/usr/lib/jvm/java-17-openjdk`). Not on a device yet.

2026-12-07 (whole-app audit fixes, each finding first verified in the code; PR into
`dev`, branch `fix/whole-app-audit`): **a missed-dose notification's Taken/Skip now
commits** (was `apply()`, so a kill in its ~100 ms window lost the answer while the
cancel committed -- the dose could be recorded missed although taken), with the same
rollback-on-failed-commit as the alarm screen. **The alarm screen's own answers now
write the answered marker too**, and the screen's answered filter also consults
`pending_action_*` (at/after the ring's start, like `RingingDoseStore`), so a screen
Android rebuilds from its first intent after a kill no longer re-lists a dose the
screen itself answered -- Snooze there is a no-op for it instead of re-arming it.
`dueAgain` clears only the answered marker -- a SNOOZE record is removed by
`ackPendingAction` once Dart has stored the outcome, and until then the readers treat
it as an answer for its ring only until the deadline saved with it
(`pending_action_snooze_until_<id>`), so the snooze's own ring is never hidden by a
stale record. **Snooze keeps the dose's real ring start** (`ringStart =
triggerAt`), so a reboot during a snooze counts the 2 h window from the dose.
**The Today screen warns when the "Medication alarms" channel is off** (the ringing
notification and the lockscreen takeover are silently dropped then), with a Fix button
opening that channel's settings (`isAlarmChannelBlocked`/`openAlarmChannelSettings`).
Lows: `fired_at_` commits; `scheduleDose`'s already-fired check reads both prefs
copies (`FiredAlarmEvents.hasFired`); `_armAlarms` catches per-dose
`PlatformException` into `unarmedAlarms` like the orphan loop; `AlarmReceiver` now
writes the ringing store **before** `forget()` (a reboot in the old gap found the dose
in neither store and lost the ring); backup `decode` rejects duplicate
(medication, scheduledAt) slots; `Dose.fromRow` returns null on a NULL
medication_id/scheduled_at row and the queries skip it; `BackgroundSync.finish()`
guards `engine.destroy()` with try/finally so `running` can't stick true; backup
timestamps keep sub-second digits when present. Dart tests cover each (rearm,
backup, row, channel-warning files); Kotlin tests (AlarmActivityTest,
AlarmPathFixesTest) run in CI -- `android/gradlew` is still generated-only, so they
were not run locally. `flutter analyze` clean, `flutter test` green (Warsaw + Nuuk).
CodeRabbit round on the PR (5 threads, all fixed): the reboot registry now stores
`armedAt` (the armed deadline, e.g. a snooze's) separately from `triggerAt` (the ring
start), so `rearmAll` re-arms a snoozed dose at its deadline while the 2 h grace still
counts from the dose; `dueAgain`'s removals commit (a lost apply could leave the old
answer on disk and hide the ring after a reboot); the screen's answered check is
presence-based again for the answered file (the wall clock can move backward between
ring and answer -- the marker is durably cleared on every fire), with the ring-start
time guard kept only for `pending_action_*`; a failed save on the missed-dose
notification no longer cancels the alarm or clears the reminder (retry stays possible);
the blocked-channel Robolectric test no longer delete+recreates a channel (the shadow
restores deleted ones). Follow-up on the same thread: a failed Taken/Skip save on the
missed-dose notification now re-posts it with a "Couldn't save that answer — tap Taken
or Skip again." note (buttons still armed, same shownAt), instead of only logging;
the buttons are kept only when the stored snapshot is that same single-dose
notification (or none exists, i.e. a pre-snapshot notification across an update), so
a newer multi-dose notification stays buttonless (its note says to open the app).
Second CodeRabbit round (9 findings, all fixed): SNOOZE pending_action records never
hide a ring anymore (screen filter and RingingDoseStore both ignore them, so a stale
copy in the credential prefs can't suppress a snooze's ring); rearmAll keeps an entry
while its armedAt deadline is still ahead even past the 2 h grace (a snooze rings
after a reboot then too); BackgroundSync.finish() is internal with a destroyEngineForTest
hook (teardown-failure regression tests) and rejects channel calls from a superseded
engine; the channel warning now covers importance below HIGH (full-screen intents
need HIGH+), not just NONE; backups refuse to replace today's file when a damaged dose
row would be silently omitted (doseRowCount vs allDoses); the restore toast reports
refused alarms via unarmedAlarms instead of claiming "Alarms re-armed". Third CodeRabbit
round (4 findings): **a SNOOZE now saves its deadline with the action**
(`pending_action_snooze_until_<id>`, same commit), and both answered-readers
(`AlarmActivity.isAnswered`, `RingingDoseStore.wasAnsweredForThisRing`) treat a SNOOZE
record as an answer for its ring only until that deadline -- so a kill between the
action commit and the answered-marker write no longer resumes the old ring early or
re-lists the snoozed dose on a rebuilt screen, while a stale record (no deadline, or
the credential-prefs copy) still never hides the snooze's own ring; `ackPendingAction`
removes the deadline key too. **Backups read the dose rows once**
(`allDosesWithRowCount`): the parsed list and the damaged-row count come from the same
snapshot, so a background-sync insert between two queries can't falsely refuse a
healthy backup; the damage guard now runs before the empty-snapshot return (no
medications + only damaged dose rows still warns), and the error says the rows stay in
the database but are left out of backups and app lists (they are not visible in
Today). Kotlin tests: AlarmServiceRestartTest (snooze suppression window, redelivery,
stale record) and AlarmActivityTest (deadline saved with the action, rebuilt screen
closes until the deadline); Dart test for the all-damaged case in
backup_unrestorable_test.dart. Fourth CodeRabbit round (7 findings): cancellation and
answer paths no longer trust parsed dose rows -- `pendingDoseIds`/`pendingDoseIdsBetween`/
`pendingDoseIdsForMedication` return raw pending ids (restore, orphan reconciliation and
medication cancel now reach damaged rows' armed alarms; orphan cancellation keeps the
row, only the parsed path deletes), and `applyPendingAlarmActions` checks
`doseRowExists` (no parsing) so a Taken/Skip on a damaged row is applied by id instead
of being acked away lost; `readSnapshot()` reads medications and dose rows in ONE
transaction so a restore can't interleave into a mixed backup, and the damaged-row
count comes from that same read; backup `decode` keys duplicate slots on
`(medicationId, millisecondsSinceEpoch)`, not DateTime microseconds;
`showSaveFailed` on a pre-snapshot notification now reuses the ORIGINAL delete intent
(never advances the dismissal cutoff) and writes no snapshot; `BackgroundSync`'s
superseded-engine guard is extracted to `onChannelCall` with a regression test.
Fifth CodeRabbit round (3 findings): orphan reconciliation reads the pending rows
ONCE (`pendingDoseRowsBetween`) and derives both the parsed doses and the
unreadable rows' ids from that single result, so a restore committing between two
separate reads can no longer get its fresh doses' alarms cancelled; `show()` strips
any existing failure note (`withoutFailureNote`) before appending it, so repeated
failed retries on a pre-snapshot notification note the failure once; the
again-rerun in `BackgroundSync.finish()` goes through a `startForTest` hook and the
teardown-failure test asserts the rerun starts. Sixth CodeRabbit round (1 finding,
alarm path): `recordFired` now forgets the reboot-registry entry ONLY after the
ringing-store write has committed (`RingingDoseStore.readdDurable` reports it), so a
failed store write can't leave a fired dose in neither store -- a reboot or package
replace before a later successful write still re-arms the ring via rearmAll. The
service still starts either way: the ring now never waits on storage. Follow-ups:
`dueAgain` returns its commit result and `recordFired` keeps the registry entry when
clearing the old answered marker failed (a stale marker on disk would reject the saved
ring after a reboot), and `RingingDoseStore` tracks an uncommitted write process-wide
and retries the commit before `readdDurable` reports success, so an in-memory-only
ring is never mistaken for a durable one.

2026-12-06 (bug hunt for 1.2.1, each finding checked in the code and probed under
TZ=America/New_York and Europe/Warsaw): **a written backup could restore to a different
schedule.** A hand-edited row can hold a time outside 00:00-23:59 (`Medication.fromRow`
drops bad days but kept any parsed time), and `Backup.encode` wrote it through
`formatTime`, which silently normalised it (1500 -> "01:00") -- so the automatic backup's
"a written backup must restore" check passed and the file was written, and a restore then
materialised and armed daily 01:00 alarms instead of the on-device schedule. `Backup.encode`
now refuses such a time (FormatException), and `BackupService._backUp` runs encode inside
the same validated try, so the row is reported ("a medication can't be restored from a
backup (...)") and no file is written, like any other unrestorable row. Checked and left:
DST gap/repeated-hour doses keep their wall-clock slots and are never orphaned; midnight,
month/year and leap rollover all go through the DateTime constructor; same-minute doses get
one PendingIntent per dose id and share one alarm screen; snooze/taken races are closed by
the answered markers and commit-before-stop ordering (only the known sub-second re-arm
window remains); every reboot-critical prefs write commits, SQLite writes are single
statements or the restore transaction, and backup files are temp+rename crash-safe.

2026-12-05 (bug sweep, Mistral Vibe hunts, each finding checked in the code): the reboot
registry's `forget` now `commit()`s like `remember`. With `apply()` a power cut within
~100 ms of Taken on Today kept the entry, and the next boot re-armed and rang a taken dose
(`aCancelledAlarmIsOffDiskBeforeDisarmReturns`). Checked and left: a snooze still rings
after its time is removed from the med (the dose is still listed on Today, so still owed);
restore not cancelling a non-pending dose's alarm (needs an earlier failed cancel, and
AUTOINCREMENT ids can't collide).

2026-12-04 (later, from a Grok review of PR #71's state, each claim checked in the code):
**a dose ringing at a reboot or app update rings again.** A fired dose leaves the reboot
registry, and Android never restarts the service after a reboot or update, and Dart only
arms future doses, so it was silent for good. `AlarmScheduler.rearmAll` now also re-arms
whatever `RingingDoseStore.restore()` lists, 10 s after boot (skipping one this process
still rings, for BOOT_COMPLETED after LOCKED_BOOT_COMPLETED). A re-arm after a reboot keeps
the dose's own ring start (`schedule(ringStart = …)`, in the alarm extra and the registry),
so a reboot can't restart the 2 h missed grace (Macroscope, PR #72); before, a late dose
re-armed at boot got the boot time as its ring start. The Android 12 fallback
notification (`notifyInstead`) now writes its dose to the store too, since a reboot clears
the notification. Also: the registry `commit()`s (it used `apply()`, written ~100 ms later,
so a power cut right after Snooze kept SNOOZE but lost its alarm; Dart never re-arms a
snooze), and Taken on the alarm screen disarms its doses (a screen Android rebuilt after
Snooze offered Taken, and the snooze still rang). Checked and left: a refused alarm returns
false by design (Today banner, snooze toast); a lost `apply()` of a missed-dose
notification Taken/Skip fails safe (the dose stays missed and the notification returns).
Unit tests now include app resources (`isIncludeAndroidResources`, for `AlarmActivityTest`),
which makes `packageDebugUnitTestForUnitTest` depend on `copyFlutterAssetsDebug`.
`android/gradlew` is generated: run `flutter build apk --debug` once in a fresh worktree.
Robolectric writes `apply()` at once, so a test can't see its delay (see
`anArmedAlarmIsOnDiskBeforeScheduleReturns`). JVM-tested only.

2026-12-04: **all doses keep ringing if Android restarts the alarm service.** The service
uses `START_REDELIVER_INTENT`, which redelivers only its last start intent, so a second
dose ringing at the same time was lost. `RingingDoseStore.kt` now keeps the whole ringing
list (prefs file `dosekeeper_ringing_doses`, device-protected: dose id, medication name,
dosage, ring start) and the service reloads it on every start. Rules, each toward ringing:
- A redelivered ring rings even if the store lost it (failed write, unreadable file).
- A dose leaves the list when answered (alarm screen, Today, missed-dose notification), or
  when a stored Taken/Snooze/Skip or "answered" time is at or after its ring start. A later
  snooze ring has a later start, so an earlier answer can't hide it. Unknown start (0) is
  never hidden.
- Entries past the 2 h missed grace (`LATE_RING_WINDOW_MS`) are dropped: a force-stop or
  reboot mid-ring leaves one behind, and the next dose's screen must not list it.
- `cancelFallback` only starts the service to stop it when this process has it ringing: a
  leftover store entry doesn't mean it runs, and a background start throws.
The alarm screen commits its action before stopping the ring and keeps ringing if that
write fails. Covered by `AlarmServiceRestartTest` (5 tests). JVM-tested only; no emulator
or phone run yet.

2026-11-26: **alarm-fired evidence is acknowledged only after SQLite stores it.** The
background/foreground sync reads native `fired_at_<dose id>` records, stores them in
`doses.fired_at`, then acknowledges the same timestamp. If a sync dies or SQLite fails
before the write, the native event remains for the next sync. It reads both the
device-protected and retained credential-protected preference copies, so a failed
migration cannot hide an older event. When copies disagree, the earlier firing is saved
first and the later one remains for the next sync; records for doses removed before sync
are acknowledged too. Covered by
the `firedEvents*` tests in `AlarmRegistryTest` and the "a fired event …" tests in `rearm_test.dart`.

2026-11-26: **alarms come back after a restart before the phone is unlocked (Direct Boot).**
The gap (found in a read-only bug hunt, PR #45): with a PIN/pattern set, an app that isn't
direct-boot-aware can't run until the first unlock, and its normal (credential-encrypted)
storage stays unreadable until then. So a phone that restarted overnight (auto OS update,
dead battery back on a charger) and stayed locked rang nothing: a 07:00 dose rang at unlock
+ 10 s, or never if the unlock was over 2 h late (`LATE_RING_WINDOW_MS`).
The fix:
- `BootReceiver`, `AlarmReceiver`, `AlarmService` and `AlarmActivity` are
  `directBootAware`; `BootReceiver` also takes `LOCKED_BOOT_COMPLETED` and re-arms from the
  registry then. `BOOT_COMPLETED` still follows at unlock: it re-arms again (harmless) and
  runs the Dart sync. `MainActivity`, the missed-dose receivers and the app stay unaware.
- `DeviceStorage.kt`: every native prefs file the alarm path touches lives in
  device-protected storage (readable before unlock). The first access while unlocked moves
  all four over from the old location (`moveSharedPreferencesFrom`), together. A move copies
  the old file over the new one, so a later or retried move would overwrite what was written
  since (CodeRabbit, PR #46): a failed move (disk full) deletes the old file instead, losing
  its contents (the next sync re-records the alarms; settings fall back to defaults). On an update that happens at
  `MY_PACKAGE_REPLACED`, seen on the emulator.
- **What's readable before unlock** (privacy): `dosekeeper_armed_alarms` (dose id -> time,
  medication name, dosage: the alarm label, for the next 3 days), `dosekeeper_native` (dose
  ids with fired / Taken / Snooze / Skip times, and when the missed-dose notification was
  swiped), `dosekeeper_answered_doses` (dose ids), `dosekeeper_settings` (snooze length,
  louder-alarm switch), `dosekeeper_ringing_doses` (the doses ringing now, with their labels,
  since 2026-12-04). Not there: notes, schedules, history, the database, the backup folder.
- Taken and Snooze **work while locked**: they're the same prefs records as before, and the
  sync at unlock puts them in the database. `BackgroundSync.request` skips while locked (the
  database and Flutter's files are in normal storage).
- While locked the sound plays from Settings' alarm URI (Android keeps its own copy in
  device storage), with the chosen ringtone as the backup, and the other way round unlocked.
- The ringing notification is now `FOREGROUND_SERVICE_IMMEDIATE`: Android 12+ held it, and
  so the alarm screen, back 10 s (the ring itself was on time). Not new, seen while testing this.
- First native unit tests: `android/app/src/test/.../AlarmRegistryTest.kt` (Robolectric),
  `./gradlew :app:testDebugUnitTest` in `android/`, also in CI. Locally it needs
  `JAVA_HOME=/usr/lib/jvm/java-17-openjdk` (the JDK Flutter is set to); the default JDK 27
  fails in Gradle's `jlink` step.
**Tested on the Android 16 emulator (`dosekeeper-test`, headless `-no-window`), PIN set,
2026-11-26:** after `adb reboot`, `dumpsys user` showed `RUNNING_LOCKED`, the log showed
`LOCKED_BOOT_COMPLETED` and the skipped sync, and `dumpsys alarm` listed the same dose
alarms as before. The dose rang on time while still locked (alarm-stream player in
`dumpsys audio`, alarm screen over the lockscreen); Taken there stopped it; after unlock the
database had it `taken` with `fired_at` on time. A second run: screen at +0.03 s, and Snooze
while locked re-armed it 10 minutes out. Checks: before unlock, `run-as` can't reach normal
storage, but `run-as dev.susiee.dosekeeper cat
/data/user_de/0/dev.susiee.dosekeeper/shared_prefs/<file>.xml` works; `/sdcard` doesn't
exist yet (put `uiautomator dump` output in `/data/local/tmp`). Unlock headless: `input
keyevent KEYCODE_WAKEUP`, swipe up, `input text <PIN>`, Enter; remove the PIN with
`locksettings clear --old <PIN>`.
**Not yet on a real phone.** ColorOS may not deliver `LOCKED_BOOT_COMPLETED` to an app that
isn't allowed to auto-launch, like `BOOT_COMPLETED`.

2026-11-09: **alarms stay armed with the app never opened, and follow time zone changes.**
Before, alarms were armed only 3 days ahead and only when the app was open, so they stopped
3 days after the last open. Now Android triggers start a headless FlutterEngine
(`BackgroundSync.kt`) that runs the same Dart `DoseScheduler.sync()` (entry point
`backgroundSync` in `lib/main.dart`). One copy of the rules, in Dart: don't port them to
Kotlin. The horizon is still 3 days. Triggers: a dose alarm firing (`AlarmReceiver`, 3 s
later so ringing comes first), boot / app update (`BootReceiver`, after its native
`rearmAll`), `TIMEZONE_CHANGED` / `TIME_SET`, and a daily safety net (`setAndAllowWhileIdle`,
for schedules with no alarm for days, e.g. weekly). A firing dose alarm must not re-arm that net:
its sync can die with the process, and a daily med would then push the net back forever. The method-channel calls sync needs moved
to `AlarmChannel.kt`, shared with `MainActivity`. A time zone change works through the
existing orphan cleanup: doses off the new wall clock are cancelled and re-created.
**No `goAsync()` in `AlarmReceiver`, on purpose:** Android holds the app's next broadcast until
the last one finishes, which rang a second dose due at the same moment 3 s late.
Tested on emulators (not a real phone yet): Android 16 debug and Android 12 release, app
process killed and never opened. A fired alarm armed a dose the clock-change sync couldn't
reach; reboot brought every alarm back; New York and Tokyo zones moved them to the right wall
clock; a 5-day clock jump re-armed past the old window; Snooze and Taken caused no double alarm
(Android 16). How: `adb shell settings put global auto_time 0` (and `auto_time_zone 0`), then
`adb shell cmd alarm set-time <ms>` / `cmd alarm set-timezone <zone>`, and put both back.
**Force-stop can't be fixed:** Android deletes every alarm of a force-stopped app (seen: 0
left) until it's opened again. On ColorOS, check swiping the app away doesn't do the same.
Alarm-screen and notification answers now stay stored until the database has them
(`readPendingActions`, then `ackPendingAction`), so a sync dying midway can't lose a Taken.
Known and left alone: after flying, a dose already taken can come back at the new zone's same
wall-clock time (a west flight rings again; an east flight can show it as missed). That's the
wall-clock design, and opening the app always did the same.

2026-11-08: **an alarm screen drops doses answered elsewhere, and closes when none are left.**
Found on the Android 12 emulator: after its doses were marked Taken on Today, the alarm
screen stayed open behind, and Snooze there re-armed alarms for taken doses (they rang again
~10 min later). Every "answered elsewhere" path (Today, the missed-dose notification's
Taken/Skip, restore, deleting a med) ends in `AlarmScheduler.cancel` ->
`AlarmService.cancelFallback`, which now also calls `AlarmActivity.dropDoses`. The open
screen (`AlarmActivity.shown`, at most one: `singleInstance`) takes them off its list, so
Taken/Snooze there only touch doses still listed. The answered ids are also saved
(prefs file `dosekeeper_answered_doses`, kept 2 days; a rebuilt screen older than that closes
itself), because Android rebuilds a screen it
killed in the background from its first intent; `AlarmReceiver` and `AlarmService.startRinging`
clear an id again whenever it fires or rings, so a ringing dose can never be hidden from the
screen that stops it. Build-checked only. **Manual check still
to do** (emulator or phone): two meds at the same minute, wait for the alarm screen listing
both, press Home, mark one Taken on Today: the screen lists only the other. Mark that one
too: the screen is gone (not in `adb shell dumpsys activity activities | grep AlarmActivity`),
and nothing rings 10 minutes later (`adb shell dumpsys alarm | grep dev.susiee.dosekeeper`
shows no alarm for them).

2026-11-08: **the Android 12 fallback (PR #24 + #37) passed on an Android 12 emulator.**
Two doses at the same minute: one fallback notification listing both, its alarm screen
listing both and ringing (an alarm-stream player in `dumpsys audio`), one marked Taken on
Today left the other listed and ringing, and answering both stopped everything. The CodeRabbit
case passed too: dose C's alarm screen open, dose D due minutes later (the service then
starts directly, since the app is in the foreground), Taken on C left D listed and ringing.
No app errors in logcat. Not yet seen on a real Android 12 phone.
Found here: after both doses were answered on **Today**, C's alarm screen stayed open
behind (stale), and Snooze there would re-arm alarms for taken doses. Fixed in PR #39 (entry above).
How to repeat the test (about 30 minutes):
- AVD `dosekeeper-a12` (`system-images;android-31;google_apis;x86_64`, pixel_5). Open it from
  T3's Device panel. Its serial depends on launch order (it was `emulator-5556` here, with
  `dosekeeper-test` on 5554), so find it with `adb devices -l` (or `adb -s <serial> emu avd
  name`) and put `-s <serial>` on every adb command. `<serial>` below means that.
- `flutter build apk --debug`, then `adb -s <serial> install -r build/app/outputs/flutter-apk/app-debug.apk`.
  Android 12 has no `POST_NOTIFICATIONS` permission, so there's nothing to grant.
- Turn the fallback on: `adb -s <serial> shell am start -a
  android.settings.REQUEST_SCHEDULE_EXACT_ALARM -d package:dev.susiee.dosekeeper` and
  switch it off (this kills the app).
- Add the meds a few minutes ahead, then press Home: with the app in the foreground Android
  lets the service start, so the fallback never shows. The alarm is inexact: in this run it
  fired at the **end** of its window (about 0.75 x the time left when armed; `adb -s <serial>
  shell dumpsys alarm` shows it as `window=`), so a dose set 4 minutes ahead rang about 3
  minutes late. Android doesn't promise that; another run may fire anywhere in the window.
- The receiver logs `can't start the ringing service from the background` when the
  fallback is used. Check the notification with
  `adb -s <serial> shell dumpsys notification --noredact | grep android.title`.

2026-11-07 (review of everything since `dev-1.1.7`): the Android 12 fallback notification
(`AlarmService.notifyInstead`) now lists **every** dose due at once. It used one shared id,
so a second dose replaced the first, whose alarm had already fired and been forgotten: that
dose never showed or rang. Its alarm screen now starts ringing for each listed dose, and
`cancelFallback`/`stop` take only the handled doses off. The fallback has its own
notification id (4244), separate from the ringing service's (4242): stopping the service
removes whatever sits under its id, which used to take an unanswered fallback dose with it.
The list is kept in memory too, since `notify()` is asynchronous. **Tested on an Android 12
emulator on 2026-11-08** (see the entry above this one).

2026-11-07: the backup folder pick is **two-phase** (issue #30) -- a picked folder is
pending until the "restore or keep?" question is answered, so an unanswered pick can no
longer redirect automatic backups. See the Backup & restore entry under "Implemented".

2026-11-07: deleting a medication is a **soft delete** (`medications.deleted`, DB v3) -- a hard
DELETE cascaded through `doses` and destroyed the whole history the confirm dialog promised to
keep; the row stays, flagged `deleted = 1` + `active = 0`, hidden from user-facing lists.

2026-11-06: doses due at the same moment now share one alarm screen that lists them all,
and Taken/Snooze applies to each (before, only the latest dose got a screen). Tested on the
emulator with two meds at the same minute. The Android 12 fallback from PR #24 was tested
on an Android 12 emulator on 2026-11-08 (still not on a real Android 12 phone).

v1.1.7 was merged to `master` (PR #22) but has no `v1.1.7` tag or stable release yet: the
user may release it later. `1.1.7-debug` is on the phone, with the Google backup switch off.
`dev-1.1.8` (1.1.8+10, debug-signed, same key) was released on 2026-11-08 with everything up
to PR #39. `dev-1.1.9` (1.1.9+11, same debug key) was released on 2026-11-09 with everything up
to PR #43, including the background alarm top-up from PR #42. Neither is installed on the phone
yet. Still no stable `v1.1.x` release. `dev-1.2.0` (1.2.0+12, debug-signed, same key) was
released on 2026-12-06 from `dev` at 331b19b with everything up to PR #78. No `v1.2.0` tag:
the user chose the debug pre-release (`release.yml` only matches `v*.*.*`, so a `dev-*` tag is
never published as a stable release).

Google backup on a stock Android 16 emulator (2026-11-04), with a signed-in spare account:
switch on, `bmgr backupnow` succeeds, about 36 KB. **Switch off, it reports "Transport
rejected package because it wasn't able to process it at the time" (-1002). This repo reads
that as an empty backup, not a bug, but that's an inference:** Android doesn't document -1002
as meaning empty, and Google states no reason. On this emulator every empty run was rejected
and every run with data succeeded, across debug and release builds and
faked installers. An agent wrongly blamed `GoogleBackupAgent` for this after only testing
with the switch off, so **always test with the switch on**. Not done yet: a run with the
switch on on the real phone, and any restore. Why 1.1.5 showed "no data backed up" with the
switch on is unproven (the debug assets, now excluded, are the best guess).

The emulator is the AVD `dosekeeper-test` (Play Store image), and it opens from T3 Code's
Device panel. It is the place for anything that uninstalls, since it holds only fake data.
Before anything destructive, run `adb devices -l` and confirm the target. Put
`-s emulator-5554` on every command meant for it: it only picks the target for that one
command. The other adb examples in this file are for the phone, so they don't use it.

## Earlier: reboot audit (2026-09-24, late)

**Audit ("ponytail" + leaks) found a critical reboot gap, now fixed.** Android deletes an
app's alarms on reboot. `BootReceiver` only set a `needs_reschedule` flag, and **nothing
ever read it** (`consumeNeedsReschedule` had no Dart caller) -- so after any restart (OS
update, battery dying overnight and being recharged) *no dose alarms were armed* until
the user happened to open the app. Never hit before because the phone never rebooted
during a test. Fix: `AlarmScheduler` now keeps a native registry of every armed alarm
(SharedPreferences `dosekeeper_armed_alarms`, device-protected since 2026-11-26; added on schedule, removed on cancel and on
fire), and `BootReceiver` re-arms from it without Dart. A dose that came due while the
phone was off still rings (10s after boot) if it's within the 2h missed-grace window.
**Needs hardware verification:** with the app closed, `adb reboot`, unlock, and *without
opening DoseKeeper* run `adb shell dumpsys alarm | grep dev.susiee.dosekeeper` -- the
same alarms must be listed. ColorOS only delivers boot broadcasts to apps allowed to
**auto-launch**, so that setting must be on (README says so). Registry fills on the first
sync after installing this build, so open the app once after installing before testing.

Also from the audit:
- **Leak fixed:** `AlarmService` could leak a `MediaPlayer` -- `stop()` throwing (player
  never started, e.g. `prepare()` failed) skipped `release()`, and a failed setup left
  the half-built player unreferenced. Both paths now always release.
- **Personal data:** keep medication names, dose times and dose logs out of this public
  file. Older commits and PR descriptions still have some. The user decided on 2026-11-04
  that rewriting history isn't worth it, so don't propose it again.
- **Dead weight cut:** the reboot flag + `consumeNeedsReschedule` (Kotlin + Dart),
  `Dose.copyWith` and `DoseDatabase.medication()` (no callers), the unused return value of
  `applyPendingAlarmActions`, `LOCKED_BOOT_COMPLETED` (never delivered to a receiver that
  isn't direct-boot-aware), 58 lines of template comments in `pubspec.yaml`, and a stale
  template TODO in `build.gradle.kts`.
- **Checked clean:** no secrets/keys/tokens in any commit of the history; commit
  identities are GitHub noreply addresses; text controllers and lifecycle observers are
  disposed; cursors/streams in `BackupStore` are closed via `use`.
- **Not changed, worth knowing:** `pubspec.lock` is gitignored, so CI resolves dependency
  versions fresh on every run. Committing it would pin them, but would make the user's
  next `git pull` fail on their existing untracked lockfile -- do it with them, not to them.

## Earlier on 2026-09-24

**The app was wiped on the phone by an agent's install instruction -- all on-device data
lost.** While trying to hardware-test the low-battery warning (PR #13), an agent told the
user to run plain `flutter install`. **`flutter install` always uninstalls the existing
app first** (in any build mode) -- here before it even found out the release APK it
defaulted to didn't exist. The uninstall deleted `dosekeeper.db` (both medications and the
whole dose history, including the `fired_at` rows that proved the overnight test),
cancelled every armed alarm, and reset all three runtime grants (notifications,
exact alarms, battery-optimisation exemption). No backup existed -- the phone was the only
copy. See the new "Never uninstall" guardrail below; this must not happen again.

The user checked Android's own Google backup: it showed **no data backed up** for
DoseKeeper, so nothing was recoverable from there either.

**Response (same day): backup & restore was built** (see "Implemented"), and the lost
data was **reconstructed from this repo's own records** into a backup file for the user
to restore through the new feature. That file was handed to the user directly, **not
committed** (personal medication data, public repo). Where the records were silent it left
timestamps null rather than inventing them, and the one documented skip stayed a skip.

**Recovery verified on hardware (2026-09-24).** Installed with
`adb install -r` (data kept), restored the reconstructed file via Backup & restore.
`dumpsys alarm` then showed exactly the expected dose alarms for the next 3 days -- the
same shape as before the wipe, no strays. Today screen: doses and grid as restored, and no
warnings left except a
low-battery one -- which turned out to be **faked**: the `dumpsys battery unplug` /
`set level 15` test commands from earlier had been run and never undone (see the
"Undo every device fake" guardrail). The phone was really at 97-99% and charging. So also confirmed live: restore re-arms alarms,
the backup folder is set and the automatic backup isn't failing (neither backup warning
shows), and the permission warnings were all cleared. The user then fired the debug test
alarm and reported it works -- the ring pipeline is intact after the permission reset.

The low-battery warning (PR #13) is merged but **still not verified on hardware** --
testing it was interrupted by the wipe. Test it with fake battery readings, no rebuild
needed (see its entry under "Implemented").

Low-battery warning: **appearing confirmed on hardware** (via the faked 15%/unplugged
state, which is the intended test method, 09-24).
Still unconfirmed: it clears on plugging in, and where the Settings button lands on
ColorOS. Backup & restore: restore confirmed on hardware (above); not yet seen
directly: the `dosekeeper-backup-YYYY-MM-DD.json` file in the chosen folder
(`adb shell ls /sdcard/Documents`), or the "Backups are off" banner showing.

## Prior state (2026-09-22)

**The overnight test passed.** `doses` for two mornings in a row show `fired_at` matching
the scheduled time exactly, meaning `setAlarmClock` survived two full unattended nights of
ColorOS Doze on its own and rang on time both mornings. This is the milestone the whole
project existed to prove, and it held. (`fired_at` proves the alarm broadcast arrived on time, whenever the user got round to acknowledging it.)

**A second, self-inflicted bug was found and fixed the same day (PR #7): orphaned dose
alarms.** The user reported "there's an alarm I can't remove" -- and `dumpsys
alarm` confirmed a real `AlarmManager` alarm genuinely armed, with
no corresponding time anywhere in the medication editor. Root cause: editing a
medication's schedule only ever *added* doses for the times that remained -- editing out
a time never cancelled or deleted the already-materialised doses for the *removed* time.
Those rows sat in the database forever, still pending, still getting a real alarm
re-armed every sync, invisible in the UI because they no longer belonged to any time the
medication currently listed. Fixed with `Medication.coversSlot()` (a pure check) and
`DoseScheduler._reconcileOrphanedDoses()` (runs on every `sync()`, cancels + deletes any
pending dose that fails it -- historical/already-actioned doses are left untouched, they're
an honest record of what really happened). Verified live: `dumpsys alarm` showed the
phantom alarm before the fix and confirmed it gone (exactly the right alarms) after installing the fix and launching the app once.

Two real, hardware-verified bugs found and fixed in three days of actual use. That's
what this project is for -- keep testing like this, don't assume "it built and passed
`flutter test`" means it's trustworthy. It isn't, until it's been watched fail and get
fixed on the real device, repeatedly.

## Prior state (2026-09-20)

Pushed to `https://github.com/SusieeTheLinuxUser/dosekeeper` (public, MIT), installed on
the user's phone. `master` is branch-protected — see "Git workflow" below.

- `flutter analyze` clean, 10 unit tests passing, debug APK builds and installs, CI green.
- **A real dose was missed with no way to tell why -- root cause of everything below.**
  Checked the on-device dose history: the dose was marked `skipped`, hours late, and
  completely ambiguous. Did the
  alarm never ring (a real bug, the exact failure mode this app exists to catch), or did
  it ring and get dealt with hours later (a human choice, not a bug at all)? The database
  only recorded what the *user* did, never whether the *alarm* itself fired. No way to
  tell the two apart after the fact.
- **Fixed: `doses.fired_at` now records the moment the OS actually delivers the alarm
  broadcast, written by `AlarmReceiver.onReceive()` before anything downstream (ringing,
  the user's response) can fail or go unrecorded.** v1->v2 SQLite migration, verified live
  against the phone's real production database (not just a fresh install) -- schema
  upgraded to v2, existing dose history intact, `fired_at` correctly `NULL` on rows that
  predate the feature. **Verified end-to-end on hardware**, not just in tests: fired the
  debug test alarm, polled the on-device SharedPreferences file every second by hand, and
  watched `fired_at_999999` appear at exactly +10s (matching the alarm's own delay to the
  second) and persist until the next sync drained it. Today screen now shows "missed
  (alarm may not have rung)" vs. plain "missed" using this. Merged as PR #5.
  **This directly unblocks the overnight test** (see "Best next move") -- without it, an
  overnight failure would have been just as unexplainable as today's was.
- **First real-world alarm test (2026-09-20): partial success, one real bug found.**
  Three test medications (leftover from earlier manual testing, all coincidentally at
  09:00) fired while the user was actively using another app (scrolling, phone unlocked)
  — the full-screen intent correctly took over the screen and interrupted them, which is
  arguably a stronger proof than the earlier locked-screen test. **But:** tapping "Taken"
  closed the alarm screen without stopping the sound; the user had to force-close the app.
  Root cause: `AlarmService.startRinging()` created a new `MediaPlayer` on every `RING`
  intent without stopping the previous one first. Three doses at the same instant meant
  three overlapping `MediaPlayer`s; dismissing one only ever stopped the most recently
  created one, leaving the others orphaned and looping forever, un-stoppable short of
  killing the process. Fixed by releasing all ringing resources (player/vibrator/wakelock)
  at the top of `startRinging()`, not just in `onDestroy()`. **Confirmed fixed (2026-09-20,
  09:19):** fired a single debug test alarm on the rebuilt APK, tapped Taken, sound fully
  stopped — no force-close needed. (Side note from that test, not a bug: the full-screen
  activity didn't auto-launch immediately because the app happened to be in the foreground
  when it fired — Android only auto-launches a full-screen intent when the screen is
  off/locked or the posting app is backgrounded; foregrounded, it correctly falls back to
  a tappable notification instead. Expected behavior, not something to "fix".)
  **Still needed: a proper overnight test** (phone idle/locked for hours, not actively in
  use) — hasn't happened yet. Known remaining rough edge: if two doses genuinely overlap, the second
  one's ring silently replaces the first's on-screen alarm activity's underlying audio
  without updating what's on screen (stale medication name until dismissed) — acceptable
  for now since the critical defect (sound literally impossible to stop) is fixed; true
  concurrent-dose UX would need the alarm activity to track multiple pending doses, not
  built.
- **First real hardware alarm confirmed.** Added a debug-only "Test alarm (10s)" button
  (`AlarmBridge.testAlarm`, wired to the native `testAlarm` handler that already existed
  in `MainActivity.kt` but had no caller) and fired it through the real
  `AlarmManager.setAlarmClock()` path while the phone was locked. User confirmed: screen
  woke, full-screen alarm took over the lockscreen, audio played, Taken button worked.
  **Still needed before trusting it day-to-day: an overnight test.** One successful manual
  trigger is not the same as surviving ColorOS's background killer over hours asleep.
- **Bug found and fixed during this test:** the manifest declared `POST_NOTIFICATIONS`
  but nothing ever requested it at runtime (dangerous permission on API 33+). Without it
  the OS silently dropped the notification the full-screen intent rides on — audio still
  played (independent MediaPlayer path) but the lockscreen takeover would have silently
  failed. Added `hasNotificationPermission`/`requestNotificationPermission` to
  `MainActivity.kt` + `AlarmBridge`, and a Today-screen warning banner matching the
  existing exact-alarm/battery-optimisation pattern. This was a real silent-failure gap,
  exactly the class of bug this project exists to catch — glad we tested before relying
  on it.

### Implemented

- **Medication notes** — the existing notes field can be edited and appears with the
  medication schedule in the medication list (e.g. "Take with food").

- **Native alarm layer** (`android/app/src/main/kotlin/dev/susiee/dosekeeper/`)
  - `AlarmScheduler.kt` — `AlarmManager.setAlarmClock()`. Chosen deliberately: it is the
    only alarm API Android treats as a genuine user alarm clock (Doze-exempt, App
    Standby-exempt, shows in the status bar). Do not "simplify" this to `setExact` or WorkManager.
  - `AlarmService.kt` — foreground service that rings. Plays on the **alarm** audio stream
    (audible on silent/vibrate), raises volume if muted, loops, vibrates, holds a wake lock,
    `START_REDELIVER_INTENT` so it comes back ringing if killed mid-ring.
  - `AlarmActivity.kt` — native full-screen alarm over the lockscreen, turns the screen on.
    Native (not Flutter) on purpose: must appear instantly from a cold process. Back button
    is intentionally a no-op. Writes TAKEN/SNOOZE to SharedPreferences.
  - `AlarmReceiver.kt` / `BootReceiver.kt` — receiver hands straight off to the service
    (~10s limit); boot receiver re-arms every alarm from `AlarmScheduler`'s native
    registry (incl. OEM quickboot actions) -- see "Earlier: reboot audit" for why.
  - `MainActivity.kt` — MethodChannel `dev.susiee.dosekeeper/alarms`.
- **Dart side** — `models/medication.dart` (Medication, Dose, status logic),
  `data/database.dart` (SQLite), `services/scheduler.dart` (materialises doses 3 days ahead,
  arms alarms, drains native outcomes), `services/alarm_bridge.dart`, and UI
  (`today_page`, `medications_page`, `medication_edit_page`, `history_page`).
- **Self-diagnosis** — Today screen warns if exact alarms are blocked, battery
  optimisation is on, or notification permission is denied, with one-tap links to the
  system settings/dialogs that fix each.
- **Persistent missed-dose notification** (`OutstandingNotifier.kt`, `DoseScheduler._updateOutstandingNotification`)
  — a notification (separate channel from the ringing alarm,
  no sound) that shows whenever any dose is past its 2h missed-grace period and still
  pending. Recomputed on every `sync()` call (app open, resume, after saving a med, after
  marking a dose), so it clears itself once the dose is marked taken/skipped. Verified on
  device by inserting a fake overdue dose directly into the SQLite DB: notification
  appeared with the right medication name and cleared once the fake row was removed.
  (That build also couldn't be swiped away; see below.) Known gap: only updates when the app actually
  runs some code (open/resume) — there's no background job keeping it fresh purely from
  time passing while the app sits closed. Acceptable for now since the ringing alarm is
  the primary mechanism; this is the backstop for after that's been seen and ignored/missed.
  **Swipeable since 2026-11-04** (`OutstandingDismissedReceiver`,
  `DoseScheduler.undiscardedMissed`): the Today screen only lists today, so an older missed
  dose could never be resolved, and the notification came back on every app open for days.
  A swipe now records the `shownAt` of that notification; doses already overdue by then
  never bring it back, and doses missed later still do. They stay missed in the history
  (nothing is rewritten). Not in the JSON folder backups, so restoring one can show old
  doses once more.
  **Verified on hardware 2026-11-04** (1.1.0-debug, installed over the old build with data
  intact): swiped it, closed and reopened the app, and it stayed gone. Still unproven on the
  device: a dose missed *after* a swipe brings it back (unit-tested only). Known, on
  purpose: a dose back-filled after a swipe (a medication added or edited with a time up to
  12h ago, which never had an alarm) doesn't notify if it was already overdue when the swiped
  notification was shown. The Today screen still lists it.
- **Taken/Skip on the missed-dose notification** (`OutstandingActionReceiver` in
  `OutstandingNotifier.kt`, `DoseScheduler.singleActionableDoseId`) -- only when the
  notification covers exactly one dose; with several, marking them all from one tap is too
  easy to get wrong, so the tap just opens the app. A receiver (no screen opens) writes the
  same `pending_action_<id>` record the alarm screen does (`SKIPPED` is new), cancels any
  armed alarm/snooze for the dose, and clears the notification. `sync()` now applies these
  records first, so no caller can re-list an answered dose as missed. Unit-tested and
  CI-built only -- **not yet verified on the real device**.
- **GitHub-style adherence grid** (`lib/ui/adherence_grid.dart`) — on the Today screen,
  above the dose list. One column per week, one row per weekday, coloured by taken/total
  for that day (grey = no dose that day, red = fully missed, green shades = partial-to-full).
  Fixed a real bug while building it: `DoseDatabase.dailyAdherence()` counted a dose in a
  day's total the instant it was scheduled, before its time arrived -- so today showed
  solid red at 00:19 for doses due at 09:00 that hadn't happened yet. Fixed by excluding
  doses whose `scheduledAt` is still in the future from the count entirely. Caught by
  actually looking at a screenshot from the device, not just `flutter analyze`/`test`.
- **Debug test-alarm button** — app bar, `kDebugMode`-gated only, confirm-dialog gated
  too. Fires a real alarm N seconds out through the actual `setAlarmClock` pipeline.
  Use this for every future hardware check instead of waiting on a real medication's
  scheduled time. Confirmation dialog added after a scare: it sits on the shared app
  bar on every screen, and on this phone a tap of it got delayed by ColorOS's own
  alarm helper (`OplusAlarmManagerServiceHelper`) and fired minutes later, coinciding
  with the user adding a real medication and looking like the add flow itself was
  ringing alarms. It wasn't (verified via the on-device DB) — but an unconfirmed,
  always-visible "fire a real alarm" button was a real foot-gun regardless.
- **`doses.fired_at` tracking** (`AlarmReceiver.kt`, `AlarmChannel` read/ack methods,
  `AlarmBridge.readFiredEvents`, `DoseScheduler._applyFiredAlarmEvents`) — records the
  instant the OS delivers the alarm broadcast, independent of the user's response. See
  "Prior state (2026-09-20)" for the full story and the on-device verification. This is what
  made the overnight test conclusive instead of another "who knows" — proved the morning
  alarm fired exactly on time two nights running, not just that the user eventually
  marked something taken.
- **Orphaned-dose reconciliation** (`Medication.coversSlot`,
  `DoseScheduler._reconcileOrphanedDoses`, `DoseDatabase.deleteDose`) — runs on every
  `sync()`. Cancels the native alarm and deletes any future *pending* dose whose exact
  time/day no longer matches its medication's current schedule (or whose medication is
  gone/inactive). Found live: editing a medication's times only ever added doses for the
  times that remained, never cleaned up doses for times that were *removed* -- they sat
  in the DB forever, still pending, still getting a real alarm re-armed every sync,
  invisible in the editor since they no longer belonged to any time the medication
  currently listed. Historical (already taken/skipped) doses are left alone on purpose --
  they're an honest record of what happened, orphan or not.

- **A refused alarm can't stop the others** (2026-11-06, from a CodeRabbit note on PR #24).
  `AlarmScheduler.schedule` catches any `RuntimeException` (e.g. `IllegalStateException` at
  Android's ~500 per-app alarm limit), logs it, skips the registry and returns `false`.
  Before, one throw became a `PlatformException` that stopped `sync()` (later doses unarmed,
  Today stuck loading) and stopped a reboot re-arm part way. `DoseScheduler.unarmedAlarms`
  counts refusals per sync and Today shows "Android refused N alarms" with a Retry, since a
  refused alarm never rings. A refused snooze keeps the alarm ringing, with a toast, and undoes any snoozes that did arm (`AlarmScheduler.disarm`). Not reproduced on a device:
  hard to force a refusal.

- **Low-battery warning** (`MainActivity` `isBatteryLow`/`openBatterySettings`,
  `AlarmBridge.isBatteryLow`, `TodayPageState._batteryLevelOk`) — fourth Today-screen
  self-diagnosis card: shows when battery is <= 20% (`LOW_BATTERY_PERCENT`) **and**
  unplugged, since a phone that dies overnight can't ring. Reads the sticky
  `ACTION_BATTERY_CHANGED` broadcast (no permission needed); unknown level reads as "fine"
  to avoid false alarms. Button opens battery-saver settings, falling back to main
  Settings if an OEM build doesn't resolve that intent. Only re-evaluated on
  `refresh()` (open/resume/pull-to-refresh), same as the other warnings. CI-verified
  only (analyze/test/build) -- **not yet verified on the real device**. Test it by faking
  the battery state over adb; no code change or reinstall needed. (Raising the
  threshold alone won't work: a phone on a USB cable reports as plugged in, so the card
  correctly stays hidden.)
  ```bash
  adb shell dumpsys battery unplug        # report "not plugged in"
  adb shell dumpsys battery set level 15  # card should appear (pull to refresh)
  adb shell dumpsys battery set ac 1      # "charger" at 15% -> card should hide
  adb shell dumpsys battery set ac 0; adb shell dumpsys battery set level 50  # hidden
  adb shell dumpsys battery reset         # ALWAYS undo, or the fake sticks until reboot
  ```
  Also check that the Settings button lands on a sensible screen on ColorOS.

- **Adjustable snooze length** (`SnoozePrefs.kt`, Info page "Snooze length") — the alarm
  screen's Snooze waits 5/10/15/30 minutes (default 10, chosen on the Info page). Stored
  in its own native SharedPreferences file (`dosekeeper_settings`), not Dart or the DB,
  because `AlarmActivity` snoozes while Dart may not be running; unknown values fall back
  to 10 there. The alarm button label ("SNOOZE N MIN") shows the chosen length. Not in
  the JSON folder backup (dose data only); Google backup carries it like any preference.

- **Gradually louder alarm** (`SnoozePrefs.volumeRamp`, Info page "Gradually louder
  alarm") -- opt-in, **default off**: an alarm must stay full volume unless the user
  explicitly chooses otherwise. When on, `AlarmService` starts the `MediaPlayer` at 10%
  (`setVolume`, which only scales against the alarm stream -- the stream volume itself is
  never touched) and a main-looper `Handler` steps it up evenly to full over 30 seconds,
  then leaves it at full; when off, ringing behaves exactly as before. Stored in the same
  native `dosekeeper_settings` prefs file as the snooze length, for the same reason
  (AlarmService rings while Dart may not be running), and likewise not in the JSON folder
  backup. Ramp callbacks are cancelled in `releaseRingingResources()`, which covers every
  stop/release path including a re-ring that replaces the player. The Android-12 fallback
  ring (`notifyInstead`, a notification sound played by the system) can't ramp -- only the
  service's own player does. CI-verified only -- **not yet verified on a real device**:
  check the ramp is audible from quiet up to full, and that Taken/Snooze or a second
  simultaneous dose mid-ramp never crashes or leaves it stuck quiet.

- **Info page** (`lib/ui/info_page.dart`, app-bar info icon) -- version as Android reports
  it, so it matches App info. Debug builds get a `-debug` suffix (`versionNameSuffix`). The
  source link hands off to the browser with an intent, so release builds still need no
  network permission. Tapping Version 10 times shows "But nobody came...": a deliberate
  joke about Android's tap-to-become-a-developer, not a leftover. One in 10,000 of those
  shows a JoJo line instead, also on purpose.

- **Android's Google backup is opt-in** (`GoogleBackupAgent`, switch on the Backup & restore
  page, off by default). `allowBackup` is fixed at build time, so the choice lives in the
  agent: off hands Android nothing, which also skips phone-to-phone transfer. The switch is a
  file in `noBackupFilesDir`, so a restore can't turn it back on, and the agent re-arms alarms
  from the restored registry once a restore finishes (untested on hardware). Backup rules exclude
  `app_flutter`: a debug build unpacks about 57 MB there, over the 25 MB limit, which is the
  likely reason Android showed "no data backed up" on the debug-installed phone. It adds no
  network permission or account, since Android does the upload. It isn't a Drive folder of
  readable files: that would need sign-in and network access. Switch seen on hardware; **a real
  backup through it is confirmed on an emulator only** (see "Current state"). Check with `adb -s <serial> shell bmgr backupnow dev.susiee.dosekeeper`, with the switch on: on the emulator, off was rejected with -1002, which we read as an empty backup.

- **"As-needed" (PRN) medications** (DB v4, backup format 2) — a medication can be
  as-needed instead of scheduled: the editor's "As needed (PRN)" toggle clears its
  times/days, and optional safety limits (minimum hours between doses, max doses per
  24h; empty = no limit) can be set. PRN meds create no new scheduled doses
  (`DoseScheduler._materialiseDoses` skips them, `Medication.coversSlot` is false for
  them), and their FUTURE pending rows are reconciled away on every sync (including
  rows beyond the horizon window), plus overdue rows still inside the 2h grace.
  Removal happens only after the alarm cancel succeeds: if the cancel fails, the
  pending row is kept and retried on a later sync, and its alarm may still ring
  until then (the safe side).
  Past rows that are already missed are history and are NEVER deleted (missed stays
  missed, the adherence grid keeps them); Today's dose list and the outstanding-
  notification pass both skip PRN meds, so leftover rows can't surface. The Today
  screen has an "As needed" section with a "Took one" button per med showing "last
  taken 3h ago · 2 in last 24h"; if a limit would be exceeded a warning dialog asks
  first ("Last dose was 1h ago, the minimum gap is 4h. Log anyway?") — a warning only,
  never a block, and not medical advice. Logging stores a row in the new `prn_logs`
  table (`id`, `medication_id`, `taken_at` epoch ms) with the exact time, with an
  Undo snackbar for a few seconds; a wrong entry can be deleted later on the History tab.
  The limit maths live in `PrnLimits` (pure, unit-tested). Schema v4
  is additive only: `medications.as_needed` (default 0), `medications.min_gap_minutes`,
  `medications.max_per_24h` (both nullable), and the `prn_logs` table — migration
  tested from a planted v3 database (`test/migration_from_v3_test.dart`). Backups:
  format 2 adds `asNeeded`/`minGapMinutes`/`maxPer24h` per medication and a top-level
  `prnLogs` list; format-1 files still decode (new fields default, no logs) — tested in
  `test/backup_prn_test.dart`, and `replaceAll` re-ids PRN logs on restore.
- **Last evening's doses on Today** (`lastEvening` in `TodayPageState.build`) -- just after
  midnight, a dose from before it that is still inside its 2 h can be answered on Today.
  - It stands under "Yesterday, …", above today's date, and its row says "Yesterday 23:30" too.
    Never put it under today's date: a tap meant for it would mark tonight's dose of the same
    medicine and turn that alarm off.
  - It leaves Today when its 2 h are over (the page looks every minute). That is when History
    starts to list it as missed, so an unanswered dose is on exactly one of the two (a deleted
    medicine's is on neither for those 2 h, at any time of day). Both count like
    `Dose.effectiveStatus`: change one alone and a dose is on both, or on neither.
  - A snooze doesn't make it stay longer. Only the native side knows when a snooze ends, and
    History and the missed-dose notification count from the dose as well. So the widget can still
    call a snoozed dose due when Today has let go of it. The alarm screen and History answer it.
  - Answered after midnight, it stays for the rest of its 2 h: the tap must show its result.
    Answered before midnight, it is only in History.
- **Dose history** (`lib/ui/history_page.dart`, the History tab) -- past doses by day,
  newest first, with a filter per medication (deleted ones included, their history is kept).
  - Listed: every answered dose, every missed one and every as-needed log. An unanswered dose
    still inside its 2 h grace is Today's business and isn't listed.
  - A wrong entry changes to taken, skipped or missed. "Marked HH:mm" is when that was
    answered or corrected, never a claim that it was taken then. A dose still due offers "Not
    taken yet" instead of missed (while its medication still has that time), and `undoMark` +
    sync arm its alarm again.
  - A menu pick goes through each item's own `onTap`, never `onSelected`: that one belongs to
    whichever dose is in the row by then, and an alarm answered while the menu is open moves
    the list. The pick then hit the neighbour, and could ring a dose already taken.
  - Answering a missed dose here also cancels its alarm: a snooze can still be armed for a
    dose that already reads as missed, and an answered dose must not ring.
  - An as-needed log can only be deleted (after a confirm), not moved to another time. The
    limits need no extra step: Today reads the logs again before every "Took one".
  - A dose changed to missed can bring up the missed-dose notification, by the same rules as
    any other missed dose.
  - One change at a time: the buttons are off until the alarms are updated, or the first
    change (or its Retry) could undo the second.
  - If an alarm-screen answer could not be stored, a line above the list says so: the dose
    would otherwise just read as missed.
  - **Export** (`_export`) saves every dose listed, filter included, as a CSV file through
    Android's own save dialog. It is here and not on the backup page so that nobody takes it for
    a backup. Never make it restorable.
    - `lib/services/csv.dart` has what spreadsheets need: a byte order mark (without one Excel
      garbles ż), and a semicolon where the phone's language and region write 2,5 (and in
      Switzerland). Excel splits only at its own region's separator; LibreOffice and Google
      Sheets take either. No `sep=` line: it makes Excel ignore the byte order mark.
    - Everything the user typed goes through `csvText`: a name like +D3 would run as a formula,
      and LibreOffice 26.8 read the dosages "1-1-1" and "2 x 1" as dates.
    - The column says "Current dosage": the app doesn't keep the one from back then.
    - It says "saved" only once the disk, or the app the file goes to, has it all (`fsync`: a
      full disk can show as late as that). `saveCsv` cuts an older, longer file itself, since
      Google Drive refuses `"wt"`. A failed write removes the file if it can. So does a restart
      behind the save dialog, if the file is empty.
- **Pause a medication** (Medications tab, `DoseScheduler.setPaused`; DB v5, backup format 3)
  -- `medications.active` = 0, plus the new `active_changed_at`: when it was last paused or
  resumed.
  - Pausing is one database write, then the normal sync. A paused medication covers no slot, so
    its upcoming doses are cancelled and deleted like any orphan. Then nothing is left for a
    reboot or an app update to re-arm, nothing can be missed, and the grid has no rows to count.
  - A dose already due at the pause keeps its row, as history. Only its alarm or snooze stops.
    One due after the pause that still has a row (that sync never ran, say) goes: nothing in a
    pause counts as missed. So History doesn't offer "missed" for such a dose either.
  - Resuming: a slot already missed by then is not created or notified about (`overAtResume`),
    and a dose still inside its 2 h grace rings once, 10 s later.
  - As-needed medications have nothing to silence, so no Pause. Anything paused has Resume.
  - Today shows every paused medication: a forgotten pause is otherwise just silence.
  - One change at a time, like on the History tab: a resume in the middle of the pause's own sync
    would leave alarms behind that no dose belongs to.
  - Format 3, so that an app that can't pause refuses such a backup. It would restore a
    medication that is off, with no way to turn it on.
- **Home-screen widget** (`NextDoseWidget.kt`, `DoseScheduler._updateWidget`) -- what is due,
  the next dose, a snooze, or that today is done. No Taken button, on purpose: a slip on the
  home screen must not log a dose.
  - Every `sync()` ends by handing it the doses from yesterday on, also after a failed step.
    The widget never opens the database and never arms or cancels a dose alarm. The alarm
    registry can't be its source: that drops a dose when it rings and knows no answered ones.
  - An answer in the app reaches it before the sync that follows, since the app can be gone by
    then. Turn the alarm off first, always: use `DoseScheduler.silence`, not `cancelDose` alone.
  - Answers from the alarm screen and the missed-dose notification wait for the next sync, so
    it reads those from where they wait: `pending_action_*`, and a snooze's end in the registry,
    or in `RingingDoseStore` once it rings again. Both places redraw it, and the sync hands an
    answer over before it deletes it there. New native answer? Call `NextDoseWidget.refresh`.
  - Due for 2 h, then missed. After a snooze the 2 h count from its end, as in
    `RingingDoseStore`; Today counts from the dose, so it can say missed earlier (or, after
    midnight, no longer list it). Nothing ends a ring but an answer, so one left alone for 2 h
    goes on ringing while the widget says missed.
  - It says "Not up to date" rather than guess: no list, or one that is unreadable, from another
    time zone, over 48 h old, or made on a later day than the clock now says.
  - Its own redraw alarm doesn't wake the phone and comes 5 s late: Android hands the app one
    broadcast at a time, so at the same moment it could hold up a dose alarm. One held back while
    the phone slept can still come right before a ring. That costs about 50 ms (Android 12
    emulator).
  - Whatever it says about doses comes with the date. After a force-stop nothing redraws it until
    the app is opened, and an old "All done today" must not pass for today's.
  - Medicine names: home screen only. `not_keyguard` keeps it off the lock screen from Android 16
    on; an Android 15 tablet has no such switch. The list is in ordinary storage, so not readable
    before the first unlock. The opt-in Google backup takes it along, like the database.
  - A tap goes back to the open app and to the Today tab, like one on the missed-dose
    notification: since Back keeps the app open, it can be on any tab. A page or dialog on top
    stays: it can hold unsaved edits or a running restore. CLEAR_TOP is for an open file picker:
    without it a second copy of the app came up on top.
  - Changed the flags in `openToday`? A phone keeps the old ones after an update, until it
    restarts.
- **Backup & restore** (`BackupStore.kt`, `lib/services/backup_*.dart`,
  `lib/ui/backup_page.dart`, app-bar backup icon) — built after the 2026-09-24 wipe.
  - Where: a folder the **user picks** via the Storage Access Framework (no storage
    permission needed). Deliberately not app storage: everything the app owns, including
    `getExternalFilesDir()`, dies with an uninstall. The folder's files survive it; only
    the folder *permission* is lost, so after a reinstall the user picks it again.
  - When: on every Today refresh (open/resume/after any change) -- the DB only changes
    while Dart runs, so that's always current. One file per day,
    `dosekeeper-backup-YYYY-MM-DD.json`, rewritten through the day; the newest 14 kept,
    and pruning only ever touches files matching that exact pattern.
  - Format: readable, versioned JSON (`Backup` in `backup_format.dart`); times `HH:mm`,
    timestamps ISO-8601 with UTC offset. `decode` validates everything before a restore
    is allowed (wrong app, newer format, dangling ids, stored "missed", bad times).
  - Safety rules, each for a reason: never auto-write an empty DB (a fresh reinstall
    pointed at the old folder must not clobber today's real backup); picking a folder
    that already has backups offers to restore first; restore is always confirmed, is
    one SQLite transaction, re-ids everything, and first drains native outcomes and
    cancels every armed alarm (incl. snoozes) so no orphaned alarm survives it.
  - Two-phase folder pick (2026-11-07, issue #30): a picked folder is stored *pending*
    (pref `pending_tree_uri`), not active, until Dart's "restore or keep?" is answered
    and `confirmBackupFolder` moves it to `tree_uri`; every other exit calls
    `discardBackupFolder`. Before this, the picker made the folder active immediately,
    and leaving the dialog unanswered (killed app, closed page, unreadable folder) could
    let the next automatic backup write into a folder the user never confirmed.
    Automatic backups only ever use `tree_uri`; a leftover pending folder is discarded
    on the next pick. The old Dart-side `holds`/`backupsIdle` guards are gone -- the
    pending folder is invisible to automatic backups natively, so no hold is needed.
  - Today screen warns "Backups are off" (no folder / permission gone) and "Automatic
    backup failed: …", same pattern as the alarm-path warnings.
  - Restore verified on hardware 2026-09-24; see "Earlier on 2026-09-24" for what's left.

### Future feature ideas (not prioritized, not committed to)

Quality of life:
- **Taken on the home-screen widget**: it would need a guard against slips, and the same record
  as the alarm screen's Taken.

Data ownership — fits "no account, no server":
- ~~Local export/import~~ — built as backup & restore (see "Implemented"). Possible
  follow-up: a background trigger so a backup also runs on days the app is never opened
  (today it runs on every app open / change, which covers every database change -- see
  `BackupService` for why).

Deliberately NOT pursuing: multi-user profiles, cloud sync, SMS/email backup
notifications, anything else that needs a network permission or an account. Those
fight the "no account, no server" identity of the app, not just add scope.

## Best next move

**The overnight test passed and the orphaned-alarm bug is fixed (see "Prior state (2026-09-22)").**
Both proven live on hardware, not just in tests. The immediate crisis-driven work is
done; what's next is judgment, not a fixed checklist:

- **Keep periodically re-reading the on-device database**, the same way both real bugs
  this session were found -- not by asking the user "did it work?" (memory is unreliable,
  see the very first session of this project), but by pulling `databases/dosekeeper.db`
  directly and checking `fired_at`/`status`/`actioned_at` against what should have
  happened. This has a 2-for-2 track record of finding real bugs unit tests couldn't.
  Command:
  ```bash
  adb shell run-as dev.susiee.dosekeeper cat databases/dosekeeper.db > /tmp/dk.db
  python3 -c "
  import sqlite3, datetime
  c = sqlite3.connect('/tmp/dk.db')
  for id_, mid, sa, st, aa, fa in c.execute(
      'SELECT id,medication_id,scheduled_at,status,actioned_at,fired_at FROM doses ORDER BY scheduled_at'):
      f = lambda ms: datetime.datetime.fromtimestamp(ms/1000).strftime('%Y-%m-%d %H:%M') if ms else '-'
      print(id_, mid, f(sa), st, f(aa), 'fired='+f(fa))
  "
  ```
  Also worth `adb shell dumpsys alarm | grep dev.susiee.dosekeeper` periodically -- that's
  what caught the orphaned alarm, comparing what's *armed* against what's *supposed to be*.
- **New features, from "Future feature ideas" above, once the user wants one** -- nothing
  there is urgent or reliability-critical, so let the user's actual pain points pick the
  order rather than assuming one.

## Guardrails

- **Reliability over everything.** Never weaken the alarm path (alarm stream, foreground
  service, full-screen intent, `setAlarmClock`) for cleanliness or battery friendliness.
- **Don't let the user rely on this until it's proven.** They have already missed a dose
  trusting software. Until alarms are verified over several real days, say plainly that
  they should keep a backup reminder.
- **Test on the real device**, not just an emulator — OEM battery-killing is the entire
  problem class here. User's phone is OnePlus/Oppo **ColorOS**, one of the
  worst offenders (see dontkillmyapp.com).
- **Never uninstall the app on the user's phone, and never run a command that does.**
  The on-device DB is the only copy of their medications and dose history, and an
  uninstall also silently cancels every alarm and resets every permission. Concretely,
  the **only** way to install is:
  ```bash
  flutter build apk --debug
  adb install -r build/app/outputs/flutter-apk/app-debug.apk
  ```
  `adb install -r` replaces the app and keeps its data; if it can't (e.g. a signature
  mismatch), it fails and leaves the installed app alone. **Never `flutter install`, in
  any mode** -- verified in flutter_tools 3.47.4 (`commands/install.dart`, `installApp`):
  it *always* uninstalls first when the app is present. `--debug` doesn't help; a first
  version of this guardrail wrongly said it did. **Never `flutter run` either**: its
  Android install (`android_device.dart`, `installApp`) silently falls back to uninstall +
  reinstall whenever `adb install -r` fails. Stay on debug builds: a release build is signed
  with the release key when `android/key.properties` exists (see "Releases"), so it can't
  replace the debug-signed copy on the phone -- and an uninstall to "fix" that is the wipe. No
  `adb uninstall`, no `pm clear`. If an install fails, stop and ask -- the "fix" is an uninstall, which is the
  wipe. This already happened once (see "Earlier on 2026-09-24") and cost the user
  all their data.
- **Undo every device fake in the same breath.** Any command that changes the phone's
  state for a test (`adb shell dumpsys battery unplug`/`set level`, `settings put`, `cmd`
  overrides, …) goes in the same code block as its undo (`adb shell dumpsys battery
  reset`), and before moving on, confirm with the user that the undo was run. On
  2026-09-24 the battery fakes were left in place after plans changed mid-test: the phone
  showed 15% and "not charging" for an hour while really at 99%, and the user thought
  their phone was broken. Also means: a faked state can make the app's own warnings lie.
- It's a health-adjacent app but **not a medical device** — no dosing advice, no claims
  of clinical reliability.
- Open source, MIT. Keep it free and account-free.

## Environment

- Flutter 3.47.4, Dart 3.13.3 at `~/development/flutter/bin/flutter`
- Android SDK at `~/Android/Sdk` (platforms 34/35/36), Java 26, `adb` on PATH
- No Android Studio — build via `flutter build apk --debug`, install via
  `adb install -r build/app/outputs/flutter-apk/app-debug.apk` (**never** `flutter install`
  or `flutter run` -- both can uninstall; see the "Never uninstall" guardrail)
- `flutter test` and `flutter analyze` both work

## Conventions

- Update this file after any meaningful chunk of work — the user moves between Claude,
  ChatGPT/Codex, Qwen, Kimi and Z.ai, and this file is the only handoff.
- Non-trivial logic gets a test (`test/rearm_test.dart` and `test/dst_test.dart` cover scheduling and date calculations).
- Keep the native alarm layer commented with *why*, not what — the "why" is what stops
  a future contributor refactoring the reliability out of it.
- **Database:** the app and the background sync are two Dart programs on one connection.
  - Open it with `rollbackActiveTransactionOnOpen: false`. In a debug build, sqflite otherwise
    lets the second one to open it cancel the other's running upgrade or restore.
  - No transactions in everyday code: closing the app inside one locks the database until the
    process ends. That's why `consistentSnapshot` is one batch.
    Stuck anyway (say, swiped away in the middle of a restore)? Force-stop the app, then open it
    again: a force-stop also deletes its alarms.
  - Every upgrade step must work on a file that already has its change. An older build that opens
    the file lowers its version but keeps the columns, and adding one twice fails every open
    after that.
- **No session links anywhere on GitHub** (user's rule, 2026-09-24): no
  `Claude-Session:` trailer or any `claude.ai/code/session_…` URL in commit messages, PR
  descriptions or comments -- whatever an agent environment's default attribution says.
  A single "Generated with Claude Code" line in a PR is fine; don't add it twice.

## Releases

- Bump `version:` in `pubspec.yaml`, merge, then `git tag vX.Y.Z && git push origin vX.Y.Z`.
  `.github/workflows/release.yml` builds a signed release APK and publishes a GitHub Release.
- Signing: `android/key.properties` + `android/keystore/release-key.jks` (both gitignored).
  The key and its password are backed up in `~/.android/keystores/dosekeeper-release.*` on
  the user's machine (made 2026-10-31; losing it means no update can ever install over a
  release install). CI reads the GitHub secrets `ANDROID_KEYSTORE_BASE64`,
  `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS` and refuses to publish without them.
  Without `key.properties` a local release build falls back to the debug key.
- **The phone runs a debug-signed build.** A release APK can't install over it (Android
  refuses: different signature). Moving the phone to release builds means Settings → backup,
  uninstall, install the release, restore -- the user's decision, never an agent's.

- **Dev builds for testing away from the desk:** a pre-release from the `dev` branch, tagged
  `dev-X.Y.Z`. Not `vX.Y.Z-anything`: `release.yml` matches `v*.*.*`, and would publish it as
  a stable release. The debug APK must be built **on the user's machine**: only its
  `~/.android/debug.keystore` matches the phone. A CI debug build has a different key and
  won't install, and the "fix" for that is the wipe.
  How `dev-1.1.8` was made (2026-11-08): bump `version:` by PR and merge; `git fetch origin`;
  `git checkout --detach origin/dev` with a clean tree (so the APK is built from the commit
  the tag points at; since 2026-11-28 `dev` is where PRs land, so it already has the changes);
  `flutter build apk --debug`;
  check the signer matches the previous dev APK (`apksigner verify --print-certs`, SHA-256
  `05cbd6a6…5fb4`); copy it to `dosekeeper-X.Y.Z-debug.apk`; `gh release create dev-X.Y.Z
  --prerelease --target <full dev SHA>` with that file (a short SHA is rejected).

## Git workflow

Remote: `https://github.com/SusieeTheLinuxUser/dosekeeper` (public, MIT).

**Branches (since 2026-11-28):** `dev` is the default branch and where every change lands;
`master` is prod (stable `v*.*.*` releases are tagged on it). A release is a PR from `dev` into
`master`, merged with a merge commit. Both are protected by the ruleset "Protect dev and prod":
PR required, CI (`.github/workflows/ci.yml`: `flutter analyze` + `flutter test` +
`flutter build apk --debug`, check `build-and-test`) must pass, force-push and branch deletion
blocked, no bypass, so this applies to the repo owner too. Direct pushes to `dev` or `master`
are rejected.

Normal flow for any change, agent or human:
1. Branch off `dev`: `git checkout -b <kind>/<short-description> origin/dev`.
2. Commit, push: `git push -u origin <branch>`.
3. `gh pr create --base dev`.
4. Wait for CI, CodeRabbit and a fresh OpenBot Change review on the latest commit.
   Comment `@openbotgit` after each later push and fix real findings before merging.
5. Merge with a merge commit, delete the branch and verify CI on dev.

No required review count is set (solo maintainer) — the PR + passing CI is the gate, not a
second pair of eyes. Don't add required reviewers, CODEOWNERS, or multi-environment deploy
stages; this is a one-person open-source project, not a team repo.
