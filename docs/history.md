# History: why things are the way they are

Only what still explains a choice. The rest is in git and the PRs.

**The start.** This began as a project to read a commercial Bluetooth pill dispenser. That work is
done and lives in `SusieeTheLinuxUser/dosecontrol-re`. The dispenser's own app then failed to ring,
and a real dose was missed. So the hardware was dropped for a reminder the owner controls.

**2026-09-20, notifications.** `POST_NOTIFICATIONS` was in the manifest but never asked for. The sound
played, but the alarm screen would have failed without a word. That is why Today has warning cards.

**2026-09-20, a ring that couldn't be stopped.** Three doses at the same minute started three players,
and Taken stopped one. The user had to kill the app. Since then every ring frees the last one first.

**2026-09-20, a missed dose nobody could explain.** The database knew what the user did, not whether
the alarm rang. That is why `fired_at` exists.

**2026-09-22, two nights on time, and an alarm that couldn't be removed.** `fired_at` proved
`setAlarmClock` on ColorOS. The same day `dumpsys alarm` showed an alarm with no time in the editor:
editing times only ever added doses. That is where the orphan clean-up comes from.

**2026-09-24, everything on the phone was wiped.** An agent told the user to run `flutter install`,
which always uninstalls first (seen in flutter_tools 3.47.4, `installApp` in `commands/install.dart`),
and `--debug` doesn't change that. `flutter run` does the same when `adb install -r` fails. All
medicines, the history, every alarm and three permissions were gone, with no copy anywhere. Backups,
the "Backups are off" card and the "never uninstall" rule come from that day. The data was rebuilt
from notes and restored.

**2026-09-24, a forgotten fake.** A faked battery level stayed on the phone for an hour. It showed 15%
at 99%, and the user thought it was broken. Hence "undo every fake in the same block".

**2026-09-24, restarts.** After a restart no alarm was armed until the app was opened. The code only
set a flag that nothing read. That is why there is a native registry.

**2026-11-04, no more rewriting of history.** Older commits and PRs still have some personal dose
details. The owner decided that rewriting git isn't worth it.

**2026-11-04, the notification that came back for days.** Today lists only today, so an older missed
dose could never be answered. That is why a swipe counts as "seen".

**2026-11-07, deleting took the history along.** The delete cascaded, although the dialog promised to
keep it. Hence the soft delete.

**2026-11-07, two steps for the backup folder** (issue #30). An unanswered dialog could point the
automatic backup at a folder with older backups.

**2026-11-08, Snooze on a forgotten alarm screen** rang doses again that were already marked as taken
on Today. Now every answer also goes to an open alarm screen.

**2026-11-09, sync without the app.** Alarms were armed 3 days ahead, and only while the app was open,
so they stopped 3 days after the last visit. Hence the background sync. On 2026-12-10 the 3 days
became 8, for weekly medicines.

**2026-11-26, restart with a PIN.** A phone that restarted at night stayed silent until the first
unlock. Hence device-protected storage.

**2026-12-04 to 2026-12-07, kills and power cuts.** Several reviews looked at what happens when the
app dies between two writes. Hence `commit()`, `RingingDoseStore`, the order in `recordFired`, and
answers that stay until the database has them.

**2026-12-11, restore.** Old alarms used to be cancelled before the data was replaced. A restore that
failed then left the old data without alarms. Now they are cancelled after it, from a list saved in
the same transaction.

**2026-12-17, silent after a tap, a flight or a restore.** Three ways a dose could go quiet: a slip on
Skip, a time-zone jump over midnight, and a restore during a snooze. Hence Undo, slots from yesterday
on, `ringAgain`, and the guard against ringing a dose taken under its old time.

**2026-12-19, a snooze that ended while the phone was off** now gets its own 2 hours, and a second
restart can't extend them.

**2026-12-22, an upgrade cut in half.** In a debug build, opening the app right after an update could
cancel the database upgrade that the background sync was running. Solved for good the day after: an
upgrade is one call now.

**2026-12-23, a first start that never ended.** Making the tables took many calls to Android. A new
system font or colour in the middle closed the app's screen and left the database locked, and only a
force-stop helped. Hence one batch for everything that must not stop halfway.

**2026-12-23, a restore cut short.** Android closed the app in the middle of one. The data was back, but
a late dose stayed silent, and the next backup could still go to the old folder. Both were only
remembered in memory. Hence everything a restore has left to do is saved together with its data.

**2026-12-23, Back.** Closing the app with Back cut its sync short, and a back swipe closed the ringing
alarm screen on Android 16.
