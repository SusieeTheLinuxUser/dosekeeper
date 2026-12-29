# Database, backups and restore

Read this before you touch `database.dart`, the models, `backup_*.dart`, `BackupStore` or
`GoogleBackupAgent`. The database on the phone is the only live copy of someone's medicines and
history.

## Database

SQLite, `dosekeeper.db`, version 5. The main tables are `medications`, `doses` and `prn_logs`.
The first restore adds `restore_cancellations`. A refused re-ring or a schedule edited during
cleanup can create `alarm_retries`.
Both queues use local dose ids and stay out of backups. The app and the background sync are
two Dart programs that share **one** connection.

- **Keep `rollbackActiveTransactionOnOpen: true`.** The connection outlives both programs. Older
  restore code could leave a transaction open after a failure. Undo it before any more writes.
  - It is safe only because no transaction takes more than one call. When upgrades still did, it
    once cancelled one halfway.
- **No sqflite transactions, nor its `version`, `onCreate` or `onUpgrade`.** Each of those is many
  calls to Android. If the app closes between two of them (a new system font is enough), the database is
  locked until the process ends, and the app shows only its loading circle. That is why creating,
  upgrading, restoring, and reads that must fit together are one batch each, run with `apply()`.
  `commit()` on a batch opens a transaction itself.
  - For all-or-nothing dose changes, keep `saveDoseChanges` in one SQL statement. A failed batch
    can leave a transaction open. The other program can save Taken before the queued `ROLLBACK`
    arrives and undoes it. The two programs have separate queues.
  - Restore prepares temporary tables in one batch. Its last statement runs a temporary trigger
    that changes all live tables together. Even on a full disk the next caller sees the old data
    or a complete restore. Temporary cleanup can safely fail or be interrupted. The next restore
    discards leftovers first. Creating and upgrading save each step separately, with the version last.
  - `database_app_closed_test.dart` closes the app at every call. New work of this kind belongs there.
- **Every upgrade step must work on a file that already has its change** (`addColumn` checks,
  `IF NOT EXISTS`). An older build that opens the file lowers its version but keeps the columns.
  Adding one twice then fails every open: no list, no sync, no alarms.
- Upgrades so far only add. Each has a test that starts from a file of that version
  (`test/migration_from_v*_test.dart`, and `migration_reopened_test.dart` for the rule above).
  A new version needs one too.
- **Deleting a medicine is a soft delete** (`deleted = 1`, `active = 0`). A real delete cascades and
  takes the whole history with it, which the dialog promises to keep.
- `upsertMedication` never writes `active`, `active_changed_at` or `deleted`. An editor with an old
  copy open would otherwise silently pause or revive a medicine.
- **One answer never overwrites a newer one.** Use the existing conditional updates
  (`setDoseStatus` with `at`, `revertDoseToPending`, `deleteDoseIfPending`), not read-then-write.
- `fired_at` is set once. The first ring counts.

### Damaged rows

One bad row must not stop the list, the sync or the backup. But it must not vanish quietly either.

- `Dose.fromRow` returns null and queries skip the row. `Medication.fromRow` drops what it can't
  read and keeps the rest.
- Cancelling and answering work on the raw id (`pendingDoseIdsForMedication`,
  `pendingDoseRowsBetween`, `doseRowExists`). Through the parsed dose, a damaged row's alarm could
  never be turned off and its Taken would be lost.
- A damaged as-needed log throws. Skipping it would count too few doses for the limit warning.
  Today hides that medicine, and History leaves out the as-needed doses and says so.

## Backups to a folder

- **The user picks the folder** (Storage Access Framework, no permission needed). Everything the app
  owns, `getExternalFilesDir()` included, is deleted with the app. After a reinstall the files are
  still there, and the user picks the folder again.
- One file per day, `dosekeeper-backup-YYYY-MM-DD.json`, written again on every Today refresh. The
  newest 14 are kept. Pruning only touches files with exactly that name.
- **A background sync doesn't write one.** What it stored reaches the folder when the app is next
  opened. Idea, not built: a backup without opening the app.
- Never write one that is worse than what is there:
  - Not from an empty database. A fresh install pointed at the old folder would replace today's
    real backup with nothing.
  - Not when it wouldn't restore. Every backup is encoded and decoded before it is written. A time
    like 25:00 is refused: it used to come back as 01:00 every day.
  - Not when a damaged dose row or as-needed log would be missing from it. The count of the rows
    comes from the same read.
  - Not when the sync failed. An answer from the alarm screen could be missing from it.
  - Write to a temporary file first, then swap. One write at a time.
- A failure is shown on Today. A backup that quietly stopped is worse than none.
- **Picking a folder has two steps.** It is `pending_tree_uri` until "restore or keep?" is answered,
  and `confirmBackupFolder` makes it `tree_uri`. Any other way out drops it. Automatic backups
  only use `tree_uri`. Before this, closing the dialog could let the next automatic backup write
  into a folder with older backups.
- A folder that already has backups offers to restore first. A missing listing, a provider
  error or a list that is still loading stops the pick. Treating it as empty could overwrite
  today's file before the user gets that choice. During a refresh, files the provider already
  lists can still be read or replaced in an approved folder, and the picker can still read
  a backup it already offered. If a partial list omits today's file, the backup thread tries
  again every half second, up to ten times. This lets the first backup of the day start after
  a refresh. A missing listing or provider error stops all these operations immediately.

### The file

Readable JSON (`backup_format.dart`): times as `HH:mm`, moments in ISO 8601 with the UTC offset, and
milliseconds when there are any.

- Format 1: the first one. 2: as-needed medicines and `prnLogs`. 3: pausing (`activeChangedAt`).
- Older formats must keep loading, with defaults for new fields. **Raise the number when an older
  app would restore something wrong.** Format 3 exists because an app that can't pause would restore
  a medicine that is off, with no way to turn it on.
- `decode` checks everything before a restore may start: another app's file, a newer format, ids
  that don't exist, two doses at the same time (compared in milliseconds, like the database), a
  stored "missed", bad times and limits. It throws only `FormatException`, with text for the user.
- Files from before 2026-12-11 can lack as-needed logs. What is missing there can't be recovered.
- Settings, swiped-away notifications and the ends of snoozes are not in it. A restore can show an
  old missed dose once more.

### Restore

`DoseScheduler.restore`, always after a confirmation. **The order matters:**

1. Store the answers and fired times that wait natively. They belong to the old ids. If this fails,
   the restore stops before it has changed anything.
2. Replace everything in one transaction, with new ids. Ids are never reused (`AUTOINCREMENT`), so
   nothing old can hit a new dose. **What is left to do is saved in that same transaction**, because
   Android can close the app right after it:
   - The old alarms to cancel: the old pending ids go into `restore_cancellations`.
   - Late doses: a pending dose still inside its 2 hours comes back without its `fired_at`, so the
     next sync rings it once more. A dose that was snoozed at that moment would otherwise stay silent.
     One that can't ring keeps it (its medicine is paused, say).
   - The new backup folder, if the backup came from one the user just picked: id 0 in
     `restore_cancellations`. `confirmRestoredFolder` switches to it before the next backup. In the
     old folder that backup would replace the last copy of what was on the phone.
3. Only now cancel the old alarms, at the start of the sync. If the restore is rolled back, the old
   alarms and snoozes are still on. A failed cancel stays in the table for the next sync.
4. Arm the new ones.

`restore_app_closed_test.dart` closes the app at every call of all this, and checks what rings and
where the backup goes.

**Known and left alone:** if the app was closed right after step 2, an old alarm can still ring until
the next sync. That is at the latest the one 3 seconds after that ring, or on a phone that restarted,
the one after its first unlock. A Taken on it belongs to a dose that is gone, so the restored dose
rings all the same.

An error after step 2 is not a failed restore. The message must say that the data is back but the
alarms may not be (`lastRestoreSyncError`). Never say "Alarms re-armed" then. The page can't be left
while a restore runs.

## Android's Google backup

- **Off unless the user turns it on:** it is health data. `allowBackup` is fixed when the app is
  built, so `GoogleBackupAgent` hands Android nothing while the switch is off. That also skips a
  phone-to-phone transfer.
- The switch is a file in `noBackupFilesDir`. As a preference, a restore could turn it back on.
- `app_flutter` is excluded in `res/xml`. A debug build unpacks about 57 MB there, over Android's
  limit of 25 MB, and that is the likely reason why the phone once showed "no data backed up".
- After a Google restore the agent arms the registry, starts the daily safety net and saves this
  phone's boot count. Android doesn't restore alarms, and the app may not be opened for days.
- It adds no network permission and no account. A readable folder in Google Drive would need both.
- How to test it, and what `-1002` means: [testing.md](testing.md).
