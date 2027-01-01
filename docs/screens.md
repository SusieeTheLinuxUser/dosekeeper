# Screens, pause, as-needed and the widget

Read this before you touch `lib/ui/` or `NextDoseWidget`. Most rules here exist because a wrong or
missing dose on the screen leads to a wrong dose taken.

## Today

- **A failed load or sync must not look like "no doses".** The list shows what is stored, with the
  problem above it and a Retry. Never show an endless spinner, and never claim that alarms are set.
  On SQLite error 13 (storage full), warn that answers may be missing and alarms may use old times.
  Remind the user to check what they already took because an old alarm and a new one can both ring.
- Taken and Skip both have Undo. Skip is right next to Taken, and both turn the alarm off, so a
  slip would silence a coming dose for good. A failed Undo offers Retry.
- Today answers only the pending row with the id shown. If a sync replaced it or another answer
  got there first, the update changes no rows. Say the tap failed and refresh. Never offer Undo,
  cancel an alarm or pick another dose for that tap. History can still correct an answer.
  Ignore repeat taps on the same row until refresh finishes, or the second tap hides Undo.
- Snackbars with an action set `persist: false`. Flutter otherwise keeps them until dismissed, and
  they hide every later message.
- Doses still ahead don't count in the adherence grid. Otherwise today is red just after midnight.

### Last evening's doses

Just after midnight, a dose from before it that is still inside its 2 hours can be answered on Today.

- It stands under "Yesterday, …", above today's date, and its row says "Yesterday 23:30".
  **Never put it under today's date:** a tap meant for it would mark tonight's dose of the same
  medicine and turn that alarm off.
- It leaves Today when its 2 hours are over (the page looks every minute). History lists it as
  missed from then on. Both count like `Dose.effectiveStatus`: change only one and a dose is on
  both pages, or on neither. (A deleted medicine's dose is on neither for those 2 hours.)
- A snooze doesn't make it stay longer. Only the native side knows when a snooze ends. So the
  widget can still call a snoozed dose due when Today has let go of it. The alarm screen and
  History can answer it.
- Answered after midnight, it stays for the rest of its 2 hours: the tap must show its result.
  Answered before midnight, it is only in History.

## History

- Listed: every answered dose, every missed one and every as-needed log, deleted medicines
  included. An unanswered dose inside its 2 hours belongs to Today.
- "Marked HH:mm" is when it was answered or corrected. Never word it as "taken at".
- A dose that is still due offers "Not taken yet" instead of missed, as long as its medicine still
  has that time. Its alarm is then armed again.
- **A menu pick uses each item's own `onTap`, never `onSelected`.** That one belongs to whichever
  dose is in the row by then. An alarm answered while the menu is open moves the list, and the
  pick hit the neighbour, which could ring a dose already taken.
- Answering a missed dose also cancels its alarm: a snooze can still be armed for it.
- One change at a time. The buttons are off until the alarms are updated, or the first change (or
  its Retry) could undo the second.
- An as-needed log can be deleted after a confirmation, not moved to another time.
- If an answer from the alarm screen couldn't be stored, a line above the list says so.
- A dose changed to missed can bring up the missed-dose notification, like any missed dose.

### Export (CSV)

- It saves the list as shown, filter included, through Android's own save dialog. It is on this page
  and not on the backup page so that nobody takes it for a backup. **Never make it restorable.**
- It starts with a byte order mark, or Excel garbles ż. No `sep=` line: Excel then ignores that mark.
- Everything the user typed goes through `csvText`. A name like `+D3` would run as a formula.
- The country of the phone picks the separator (`BackupStore.csvSeparator`).

## Pause a medicine

`medications.active = 0`, plus `active_changed_at`: when it was last paused or resumed.

- Pausing is one database write and then the normal sync. A paused medicine covers no slot, so its
  coming doses are cancelled and deleted like any orphan. Nothing is left that a restart could arm.
- A dose already due at the pause keeps its row as history. Only its alarm or snooze stops. A dose
  that came due during the pause goes: nothing in a pause counts as missed. So History doesn't
  offer "missed" for it.
- Resuming doesn't create or report what was already missed by then (`overAtResume`). A dose still
  inside its 2 hours rings once, 10 seconds later.
- As-needed medicines have no Pause, since there is nothing to silence. Anything paused has Resume.
- Today shows every paused medicine. A forgotten pause is otherwise just silence.
- One change at a time here too. A resume in the middle of the pause's own sync would leave alarms
  that no dose belongs to.

## As-needed medicines (PRN)

- No times, no days, no alarms, nothing to miss. "Took one" writes a row in `prn_logs` with the
  exact time.
- The limits (minimum gap, maximum in 24 hours) are the user's own. They **warn and never block**,
  and they are not medical advice. `PrnLimits` does the maths.
- The usage line and limits count both as-needed logs and scheduled doses of the same medicine
  marked Taken, at the time of the mark. History corrections count immediately. No rows are copied.
- A backup can omit the time of a Taken mark. Keep the medicine visible only if that slot is
  older than both 24 hours and the minimum gap, plus a day for travel or marking early or late.
  Show that the time is unknown. A recent missing time prevents logging.
- "Took one" stores waiting alarm answers and reads the medicine and its dose history again.
  If that fails, nothing is logged. The button is off while a log is being saved, or a fast second tap skips the warning.
- The time logged is when the user confirmed, not when the dialog opened.
- When a scheduled medicine becomes as-needed, its coming doses go, and so do unanswered ones still
  inside their 2 hours. Doses already missed stay as history.
- Today's dose list and the missed-dose notification skip as-needed medicines, so a leftover row
  can't show up.

## Home-screen widget

- **No Taken button.** A slip on the home screen must not log a dose. Idea, not built: a button with
  a guard against slips. It would need the same record as the alarm screen's Taken.
- It never opens the database and never arms or cancels a dose alarm. Every `sync()` ends by
  handing it the doses from yesterday on, also after a failed step. The alarm registry can't be
  its source: that drops a dose when it rings and doesn't know the answered ones.
- An answer in the app reaches it before the sync, since the app can be gone by then
  (`DoseScheduler.silence`).
- Native answers wait for the next sync, so it reads those from where they wait:
  `pending_action_*`, and the end of a snooze in the registry or in `RingingDoseStore`. **A new
  native way to answer must call `NextDoseWidget.refresh`.**
- The sync hands the widget its new list **before** it deletes a native answer. The other way round, an
  app that is closed in between leaves the widget asking for a dose that was taken.
- Due for 2 hours, then missed. After a snooze the 2 hours count from its end. Today counts from
  the dose, so it can say missed earlier. Only an answer ends a ring, so one left alone goes on
  ringing while the widget says missed.
- It says "Not up to date" rather than guess: no list or an unreadable one, another time zone, over
  48 hours old, or a clock set back to before the day of the list.
- Its redraw alarm doesn't wake the phone and comes 5 seconds late, so that it doesn't hold up a dose
  alarm at the same moment. One held back while the phone slept can still come right before a
  ring. That cost about 50 ms on an emulator.
- What it says always comes with the date. After a force-stop nothing redraws it, and an old "All
  done today" must not pass for today's.
- Medicine names are for the home screen only: `not_keyguard` keeps it off the lock screen from
  Android 16 on. An Android 15 tablet has no such switch. Its list is in ordinary storage, so it
  can't be read before the first unlock. The Google backup, if on, takes it along.
- A tap opens the Today tab of the app that is already open, like the missed-dose notification. A
  page or dialog on top stays: it can hold unsaved edits or a running restore. `CLEAR_TOP` is for
  an open file picker; without it a second copy of the app came up.
- Changed the flags in `openToday`? A phone keeps the old ones after an update until it restarts.

## Info page and test button

- Tapping Version 10 times shows "But nobody came...", and one time in 10,000 a JoJo line. Both are
  jokes and are there on purpose.
- The source link opens the browser, so release builds need no network permission.
- "Test alarm (10s)" is only in debug builds and goes through the real alarm path. It asks first: an
  accidental tap once looked like the app ringing by itself.
