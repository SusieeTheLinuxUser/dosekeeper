package dev.susiee.dosekeeper

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationCompat

/**
 * A quiet, ongoing notification for doses that are overdue. Separate from AlarmService's
 * ringing notification: this one has no sound and doesn't take over the screen, so a missed
 * dose stays visible after the alarm itself has been silenced or ignored.
 *
 * Swiping it away discards the doses it listed: they stay missed in the history, but never
 * bring the notification back. Without that it was re-posted on every app open, for days,
 * for doses too old to appear on the Today screen and so impossible to clear any other way.
 */
object OutstandingNotifier {
    private const val CHANNEL_ID = "outstanding_doses"
    private const val NOTIFICATION_ID = 4243
    const val KEY_DISMISSED_THROUGH = "outstanding_dismissed_through"
    const val EXTRA_ACTION = "outstanding_action"
    const val ACTION_TAKEN = "TAKEN" // the strings Dart's readPendingActions expects
    const val ACTION_SKIPPED = "SKIPPED"
    private const val REQ_TAKEN = 1
    private const val REQ_SKIPPED = 2
    // What was last posted, so a failed answer save can re-post it with a note
    // (showSaveFailed) even from a fresh process.
    private const val KEY_LAST_TITLE = "outstanding_last_title"
    private const val KEY_LAST_TEXT = "outstanding_last_text"
    private const val KEY_LAST_SHOWN_AT = "outstanding_last_shown_at"
    private const val KEY_LAST_DOSE_ID = "outstanding_last_dose_id"
    private const val SAVE_FAILED_RETRY = "Couldn't save that answer — tap Taken or Skip again."
    private const val SAVE_FAILED_OPEN_APP = "Couldn't save that answer — open the app to mark the dose."

    /**
     * [shownAt] is the moment the listed doses were worked out, so a swipe discards only those.
     * [doseId] is set only when the notification covers exactly one dose -- it then gets
     * Taken/Skip buttons. With several, one tap resolving them all is too easy to get
     * wrong for medication, so the tap just opens the app as before.
     * [saveFailed] appends a "couldn't save" note to [text] (see showSaveFailed).
     * [preservedDeleteIntent] reuses an existing swipe handler instead of building one
     * from [shownAt] (showSaveFailed's pre-snapshot case, which must not advance the
     * dismissal cutoff); [remember] skips the snapshot write for that same re-post.
     */
    fun show(
        context: Context,
        title: String,
        text: String,
        shownAt: Long,
        doseId: Long? = null,
        saveFailed: Boolean = false,
        preservedDeleteIntent: PendingIntent? = null,
        remember: Boolean = true,
    ) {
        createChannel(context)
        if (remember) rememberLast(context, title, text, shownAt, doseId)

        val openApp = PendingIntent.getActivity(
            context,
            0,
            Intent(context, MainActivity::class.java).putExtra(MainActivity.EXTRA_OPEN_TODAY, true),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        // Fires on a user swipe or "clear all", never on our own cancel(). Unique data per
        // update: otherwise this one PendingIntent changes just before the notification
        // does, and a swipe in that gap would discard doses the user never saw listed.
        val dismissed = preservedDeleteIntent ?: PendingIntent.getBroadcast(
            context,
            0,
            Intent(context, OutstandingDismissedReceiver::class.java)
                .setData(Uri.parse("dosekeeper://outstanding/$shownAt"))
                .putExtra(KEY_DISMISSED_THROUGH, shownAt),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val body = if (saveFailed) {
            // The note must match the buttons: a buttonless (multi-dose)
            // notification can't offer Taken/Skip. A retry re-reads the posted
            // text (no snapshot case), which may already carry the note --
            // strip any generated note first so it never stacks up.
            "${withoutFailureNote(text)}\n${if (doseId != null) SAVE_FAILED_RETRY else SAVE_FAILED_OPEN_APP}"
        } else text
        val builder = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_popup_reminder)
            .setContentTitle(title)
            .setContentText(body)
            // Collapsed notifications show one line of content text. Without
            // BigTextStyle the couldn't-save note after the newline is hidden,
            // and a failed Taken looks as if the tap did nothing.
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setPriority(NotificationCompat.PRIORITY_DEFAULT)
            .setCategory(NotificationCompat.CATEGORY_REMINDER)
            .setAutoCancel(false)
            .setContentIntent(openApp)
            .setDeleteIntent(dismissed)

        if (doseId != null) {
            builder.addAction(resolveAction(context, doseId, ACTION_TAKEN, "Taken", REQ_TAKEN))
            builder.addAction(resolveAction(context, doseId, ACTION_SKIPPED, "Skip", REQ_SKIPPED))
        }

        (context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager)
            .notify(NOTIFICATION_ID, builder.build())
    }

    // Distinct request codes and data per action, or Taken and Skip share one PendingIntent.
    private fun resolveAction(
        context: Context,
        doseId: Long,
        action: String,
        label: String,
        requestCode: Int,
    ): NotificationCompat.Action {
        val tapped = PendingIntent.getBroadcast(
            context,
            requestCode,
            Intent(context, OutstandingActionReceiver::class.java)
                .setData(Uri.parse("dosekeeper://outstanding/$doseId/$action"))
                .putExtra(AlarmScheduler.EXTRA_DOSE_ID, doseId)
                .putExtra(EXTRA_ACTION, action),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return NotificationCompat.Action.Builder(null, label, tapped).build()
    }

    fun clear(context: Context) {
        (context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager)
            .cancel(NOTIFICATION_ID)
    }

    /** Clears it only when it is the single-dose notification for one of [doseIds]. */
    fun clearIfOnlyFor(context: Context, doseIds: Collection<Long>) {
        val prefs = DeviceStorage.prefs(context, BootReceiver.PREFS)
        if (prefs.contains(KEY_LAST_DOSE_ID) && prefs.getLong(KEY_LAST_DOSE_ID, -1L) in doseIds) {
            clear(context)
        }
    }

    /**
     * Re-posts the last notification with a "couldn't save" note, after an answer failed
     * to commit: the user must see the answer did not land. Taken/Skip buttons are kept
     * when the stored snapshot is the single-dose notification for the tapped dose -- or
     * when there is no snapshot at all (a notification posted before snapshots existed,
     * still visible across an app update): its actions are the tapped dose's, so the
     * retry keeps them. A stored multi-dose snapshot keeps the re-post buttonless (its
     * tap opens the app), so the note then says to open the app instead. Same [shownAt],
     * so a swipe still discards exactly the doses it would have.
     *
     * No snapshot at all: the re-post also keeps the ORIGINAL notification's delete
     * intent, whose cutoff is its original shownAt. Substituting the current time here
     * would let a swipe of the retry notification discard doses that became missed after
     * the original was posted but were never listed in it. The snapshot is not written
     * from this re-post either (its shownAt is not the original's).
     */
    fun showSaveFailed(context: Context, doseId: Long) {
        val prefs = DeviceStorage.prefs(context, BootReceiver.PREFS)
        if (!prefs.contains(KEY_LAST_TITLE)) {
            // A notification posted before snapshots existed, still visible across an
            // app update: re-post what is on screen with the retry note and the tapped
            // dose's Taken/Skip buttons, preserving its original delete intent.
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val current = nm.activeNotifications.firstOrNull { it.id == NOTIFICATION_ID }?.notification
            show(
                context,
                title = current?.extras?.getString(android.app.Notification.EXTRA_TITLE) ?: "Missed dose",
                text = current?.extras?.getString(android.app.Notification.EXTRA_TEXT) ?: "",
                // Never ahead of the stored cutoff: only used if no delete intent exists.
                shownAt = prefs.getLong(KEY_DISMISSED_THROUGH, 0L),
                doseId = doseId,
                saveFailed = true,
                preservedDeleteIntent = current?.deleteIntent,
                remember = false,
            )
            return
        }
        val storedDoseId = if (prefs.contains(KEY_LAST_DOSE_ID)) prefs.getLong(KEY_LAST_DOSE_ID, -1L) else null
        val retryDoseId = if (storedDoseId == doseId) doseId else null // a newer multi-dose snapshot: no answer buttons
        show(
            context,
            title = prefs.getString(KEY_LAST_TITLE, null) ?: "Missed dose",
            text = prefs.getString(KEY_LAST_TEXT, null) ?: "",
            shownAt = prefs.getLong(KEY_LAST_SHOWN_AT, System.currentTimeMillis()),
            doseId = retryDoseId,
            saveFailed = true,
        )
    }

    /** [text] without any generated failure note lines, so re-adding one never stacks. */
    private fun withoutFailureNote(text: String) = text
        .split("\n")
        .filter { line -> line != SAVE_FAILED_RETRY && line != SAVE_FAILED_OPEN_APP }
        .joinToString("\n")

    /** Remembers what was last posted (raw values, without any failure note). */
    private fun rememberLast(context: Context, title: String, text: String, shownAt: Long, doseId: Long?) {
        // Not alarm-critical, so apply, and only when something changed: show() runs on
        // every sync while doses are overdue, and commits would block the calling thread.
        val prefs = DeviceStorage.prefs(context, BootReceiver.PREFS)
        val edit = prefs.edit()
        var changed = false
        if (prefs.getString(KEY_LAST_TITLE, null) != title) { edit.putString(KEY_LAST_TITLE, title); changed = true }
        if (prefs.getString(KEY_LAST_TEXT, null) != text) { edit.putString(KEY_LAST_TEXT, text); changed = true }
        if (prefs.getLong(KEY_LAST_SHOWN_AT, -1L) != shownAt) { edit.putLong(KEY_LAST_SHOWN_AT, shownAt); changed = true }
        val oldDoseId = if (prefs.contains(KEY_LAST_DOSE_ID)) prefs.getLong(KEY_LAST_DOSE_ID, -1L) else null
        if (oldDoseId != doseId) {
            if (doseId == null) edit.remove(KEY_LAST_DOSE_ID) else edit.putLong(KEY_LAST_DOSE_ID, doseId)
            changed = true
        }
        if (changed) edit.apply()
    }

    private fun createChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "Missed doses",
            NotificationManager.IMPORTANCE_DEFAULT,
        ).apply {
            description = "Stays until an overdue dose is marked taken or skipped, or it's swiped away."
            setSound(null, null)
            enableVibration(false)
        }
        (context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager)
            .createNotificationChannel(channel)
    }
}

/** Remembers what the user discarded, for the next sync -- the app may not be running now. */
class OutstandingDismissedReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val through = intent.getLongExtra(OutstandingNotifier.KEY_DISMISSED_THROUGH, 0L)
        // commit, not apply: a kill in apply()'s ~100 ms write window would lose the
        // swipe, and the next sync would re-post the notification for doses the user
        // already discarded. commit() still changes the in-memory copy when the disk
        // write fails, so put the old cutoff back to keep memory and disk consistent.
        val prefs = DeviceStorage.prefs(context, BootReceiver.PREFS)
        val before = prefs.getLong(OutstandingNotifier.KEY_DISMISSED_THROUGH, 0L)
        if (!prefs.edit().putLong(OutstandingNotifier.KEY_DISMISSED_THROUGH, through).commit()) {
            prefs.edit().putLong(OutstandingNotifier.KEY_DISMISSED_THROUGH, before).apply()
            Log.e("DoseKeeper/Outstanding", "couldn't persist the dismissal cutoff")
        }
    }
}

/**
 * Taken/Skip tapped on the missed-dose notification. A receiver, not an activity, so the
 * screen stays where it is (this must work from the lockscreen). Records the outcome in
 * the same SharedPreferences record the alarm screen writes and Dart already drains --
 * no second outcome store. Dart may not be running now; the next sync applies it.
 */
class OutstandingActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val doseId = intent.getLongExtra(AlarmScheduler.EXTRA_DOSE_ID, -1L)
        val action = intent.getStringExtra(OutstandingNotifier.EXTRA_ACTION)
        if (doseId < 0 ||
            (action != OutstandingNotifier.ACTION_TAKEN && action != OutstandingNotifier.ACTION_SKIPPED)
        ) {
            return
        }
        // commit, not apply: apply writes about 100 ms later, so a kill or power cut in
        // that window could lose the answer, and the next sync would record the dose
        // missed although the user tapped Taken. Same rollback on failure as the alarm
        // screen's finishWith: commit() changes the in-memory copy even when the disk
        // write fails, so the unsaved record must be put back.
        val actions = DeviceStorage.prefs(context, BootReceiver.PREFS)
        val before = actions.all
        val prefs = actions.edit()
            .putString("pending_action_$doseId", action)
            .putLong("pending_action_at_$doseId", System.currentTimeMillis())
        if (!prefs.commit()) {
            actions.edit().apply {
                for (key in listOf("pending_action_$doseId", "pending_action_at_$doseId")) {
                    when (val old = before[key]) {
                        is String -> putString(key, old)
                        is Long -> putLong(key, old)
                        else -> remove(key)
                    }
                }
            }.apply()
            Log.e("DoseKeeper/Outstanding", "couldn't persist the $action for dose $doseId")
            // The answer is NOT saved: keep the notification up and say so -- re-post it
            // with a "couldn't save, tap again" note, its Taken/Skip buttons still armed --
            // and leave the alarm alone. Cancelling and clearing here would drop the
            // reminder with nothing on disk, the way the alarm screen keeps ringing when
            // its own save fails.
            OutstandingNotifier.showSaveFailed(context, doseId)
            return
        }
        // Anything still armed or ringing for the dose -- e.g. a snooze alarm set before
        // it became missed -- must not ring for a dose that's now resolved.
        AlarmScheduler.cancel(context, doseId)
        OutstandingNotifier.clear(context)
        NextDoseWidget.refresh(context)
    }
}
