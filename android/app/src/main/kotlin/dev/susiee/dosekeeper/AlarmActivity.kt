package dev.susiee.dosekeeper

import android.app.Activity
import android.app.KeyguardManager
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import android.widget.Toast

/**
 * The ringing alarm screen. Appears over the lockscreen with the screen turned on.
 *
 * Deliberately NOT the Flutter activity: this must be able to show instantly from a
 * cold/killed process, without waiting for a Dart engine to spin up.
 */
class AlarmActivity : Activity() {

    private var doses: List<AlarmService.Due> = emptyList()

    /** Set in onCreate from SnoozePrefs; the label and the snooze use the same value. */
    private var snoozeMinutes = 10

    private var openedAt = 0L

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        outState.putLong(KEY_OPENED_AT, openedAt)
    }

    /** The dose name's size from the layout, read once (showDoses shrinks it for several). */
    private var nameTextPx = 0f

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        showOverLockscreen()

        // Not the doses answered since -- elsewhere, or by this screen itself before a
        // kill: Android rebuilds a screen killed in the background (process death) from
        // its first intent, which still lists them.
        doses = AlarmService.dosesFrom(intent.extras).filterNot { isAnswered(this, it) }
        shown = this
        // Kept across rebuilds (saved state outlives the process): when this screen first opened.
        openedAt = savedInstanceState?.getLong(KEY_OPENED_AT) ?: System.currentTimeMillis()
        // Older than the answered list remembers: it can't tell which doses were answered,
        // so close rather than let Snooze re-arm one. Its doses are long missed by then.
        val tooOld = openedAt < System.currentTimeMillis() - ANSWERED_KEEP_MS
        if (doses.isEmpty() || tooOld) { finish(); return }

        setContentView(R.layout.activity_alarm)

        // Opened from AlarmService.notifyInstead: nothing is ringing yet. On screen, the app may start it.
        if (savedInstanceState == null && intent.getBooleanExtra(AlarmService.EXTRA_RING_ON_OPEN, false)) {
            runCatching {
                // Every listed dose: doses due together share the fallback notification.
                for (dose in doses) {
                    androidx.core.content.ContextCompat.startForegroundService(
                        this,
                        Intent(this, AlarmService::class.java).apply {
                            action = AlarmService.ACTION_RING
                            putExtra(AlarmScheduler.EXTRA_DOSE_ID, dose.id)
                            putExtra(AlarmScheduler.EXTRA_MED_NAME, dose.name)
                            putExtra(AlarmScheduler.EXTRA_DOSAGE, dose.dosage)
                            // When its alarm fired (0: unknown, never hidden), not when this
                            // screen opened: opening late must not stretch the missed grace.
                            putExtra(AlarmScheduler.EXTRA_TRIGGER_AT, dose.triggerAt)
                            // Keep a late snooze active when the fallback hands it back to the service.
                            putExtra(AlarmScheduler.EXTRA_SNOOZED_UNTIL, dose.snoozedUntil)
                        },
                    )
                }
                // Ringing in the service now: the fallback's own sound must stop for them.
                AlarmService.dropFallback(this, doses.map { it.id }.toLongArray())
            }.onFailure {
                // The insistent notification keeps ringing until Taken/Snooze, so this isn't silent.
                android.util.Log.e("DoseKeeper/Activity", "couldn't start ringing from the alarm screen", it)
            }
        }

        showDoses()

        findViewById<android.widget.Button>(R.id.alarm_taken).setOnClickListener {
            finishWith(PendingAction.TAKEN)
        }
        findViewById<android.widget.Button>(R.id.alarm_snooze).apply {
            // Read here, once, so the label and the actual snooze length can't disagree.
            snoozeMinutes = SnoozePrefs.snoozeMinutes(this@AlarmActivity)
            text = "SNOOZE $snoozeMinutes MIN"
            setOnClickListener { finishWith(PendingAction.SNOOZE) }
        }
    }

    /** Shows [doses]. Again after drop(): two to one goes back to the layout's text size. */
    private fun showDoses() {
        val one = doses.singleOrNull()
        findViewById<android.widget.TextView>(R.id.alarm_med_name).apply {
            if (nameTextPx == 0f) nameTextPx = textSize
            if (one != null) {
                text = one.name
                setTextSize(android.util.TypedValue.COMPLEX_UNIT_PX, nameTextPx)
            } else { // several due at once: one line each, smaller so they fit
                text = doses.joinToString("\n") { it.label }
                textSize = 26f
            }
        }
        findViewById<android.widget.TextView>(R.id.alarm_dosage).apply {
            text = one?.dosage.orEmpty()
            visibility = if (text.isBlank()) android.view.View.GONE else android.view.View.VISIBLE
        }
    }

    /**
     * [doseIds] were answered elsewhere (Today, the missed-dose notification): take them
     * off this screen, and close it once none are left. Left listed, Snooze here re-armed
     * alarms for doses already taken, and they rang again minutes later.
     */
    private fun drop(doseIds: LongArray) {
        val left = doses.filter { it.id !in doseIds }
        if (left.size == doses.size) return
        doses = left
        if (left.isEmpty()) { finish(); return }
        // So a recreated screen (e.g. after rotating) doesn't bring the answered doses back.
        intent.putExtras(AlarmService.dosesBundle(left))
        showDoses()
    }

    override fun onDestroy() {
        if (shown === this) shown = null
        super.onDestroy()
    }

    private fun showOverLockscreen() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            setShowWhenLocked(true)
            setTurnScreenOn(true)
            (getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager)
                .requestDismissKeyguard(this, null)
        } else {
            @Suppress("DEPRECATION")
            window.addFlags(
                WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                    WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON or
                    WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON or
                    WindowManager.LayoutParams.FLAG_DISMISS_KEYGUARD,
            )
        }
    }

    /**
     * Records the outcome for Dart to pick up, stops the ringing, and closes.
     * Written to SharedPreferences rather than pushed over a MethodChannel because the
     * Flutter engine may not be running at all when the alarm fires.
     */
    private fun finishWith(action: PendingAction) {
        // Last check: Snooze must never re-arm an answered dose (answered elsewhere, or by
        // this screen's own earlier answer on a rebuilt instance) -- a no-op for those.
        doses = doses.filterNot { isAnswered(this, it) }
        val now = System.currentTimeMillis()
        if (action == PendingAction.SNOOZE) {
            val snoozeMs = snoozeMinutes * 60 * 1000L
            val snoozed = doses.filter {
                // ringStart stays the dose's own trigger time: after a reboot during the
                // snooze, rearmAll's 2 h late-ring window must count from the dose, not
                // from the snooze (Dart counts from scheduledAt the same way).
                AlarmScheduler.schedule(
                    this,
                    it.id,
                    now + snoozeMs,
                    it.name,
                    it.dosage,
                    ringStart = if (it.triggerAt > 0) it.triggerAt else now + snoozeMs,
                    snoozedUntil = now + snoozeMs, // so a snooze ringing > 2 h after the dose isn't dropped as missed
                )
            }
            // Android refused a snooze alarm. Stopping now would mean that dose never rings
            // again, so keep ringing and say so. Undo the snoozes that did arm: tapping Taken
            // next would otherwise ring them again minutes from now.
            if (snoozed.size < doses.size) {
                snoozed.forEach { AlarmScheduler.disarm(this, it.id) }
                Toast.makeText(this, "Couldn't snooze. Take it now, or try again.", Toast.LENGTH_LONG).show()
                return
            }
        }

        val actions = DeviceStorage.prefs(this@AlarmActivity, BootReceiver.PREFS)
        val before = actions.all
        val prefs = actions.edit()
        for (dose in doses) {
            prefs.putString("pending_action_${dose.id}", action.name)
                .putLong("pending_action_at_${dose.id}", now)
            if (action == PendingAction.SNOOZE) {
                // The snooze deadline, in the same commit as the action: the readers
                // suppress only the ring this snooze replaced, and only until this time --
                // the snooze's own ring must come back then. A kill between this commit and
                // markAnswered below must not leave the old ring resumable meanwhile.
                prefs.putLong(
                    "pending_action_snooze_until_${dose.id}",
                    now + snoozeMinutes * 60 * 1000L,
                )
            }
        }
        if (!prefs.commit()) {
            // commit() updates the in-memory prefs even when the disk write fails. Undo that,
            // or RingingDoseStore reads this unsaved action as an answer and drops the dose.
            actions.edit().apply {
                for (dose in doses) {
                    for (key in listOf(
                        "pending_action_${dose.id}",
                        "pending_action_at_${dose.id}",
                        "pending_action_snooze_until_${dose.id}",
                    )) {
                        when (val old = before[key]) {
                            is String -> putString(key, old)
                            is Long -> putLong(key, old)
                            else -> remove(key)
                        }
                    }
                }
            }.apply()
            if (action == PendingAction.SNOOZE) {
                doses.forEach { AlarmScheduler.disarm(this, it.id) }
            }
            Toast.makeText(this, "Couldn't save that action. The alarm will keep ringing.", Toast.LENGTH_LONG).show()
            return
        }

        // The screen's own answers mark the dose answered too: Android rebuilds a screen
        // it killed in the background from its first intent, and without this the rebuilt
        // screen would list the dose again -- and Snooze there re-arm a taken one.
        // (pending_action_* above still covers the kill between these two writes.)
        markAnswered(this, doses.map { it.id }.toLongArray())

        // A snooze already armed would ring the taken dose again: Snooze saved, then the
        // app died before this screen closed, and Android rebuilt it from its first intent.
        if (action == PendingAction.TAKEN) {
            doses.forEach { AlarmScheduler.disarm(this, it.id) }
            // A snoozed dose can outlive its 2 h grace and get its own missed-dose
            // notification. Left up after this Taken, its Skip button would overwrite the
            // answer (the later record wins). The next sync re-posts anything still missed.
            OutstandingNotifier.clearIfOnlyFor(this, doses.map { it.id })
        }
        AlarmService.stop(this, doses.map { it.id }.toLongArray())
        finish()
    }

    /** The back button must not dismiss a medication alarm. */
    @Deprecated("Intentional: an alarm you can back out of is an alarm you can miss.")
    override fun onBackPressed() {
        // no-op
    }

    enum class PendingAction { TAKEN, SNOOZE }

    companion object {
        /**
         * The alarm screen that's open, if any (singleInstance: at most one). Main thread
         * only, like everything that answers a dose. Cleared in onDestroy, so it never
         * holds a closed screen.
         */
        private var shown: AlarmActivity? = null

        /**
         * Called from AlarmService.cancelFallback: every "answered elsewhere" path ends there.
         * Also saved, for a screen Android rebuilds after killing the app in the background.
         */
        fun dropDoses(context: Context, doseIds: LongArray): Boolean {
            val saved = markAnswered(context, doseIds)
            shown?.drop(doseIds)
            return saved
        }

        /**
         * Records [doseIds] as answered, durably (commit), pruned by age so the file stays
         * small. A screen older than that closes itself when rebuilt (onCreate), so a
         * pruned id can't come back through one.
         */
        private fun markAnswered(context: Context, doseIds: LongArray): Boolean {
            val now = System.currentTimeMillis()
            val edit = answered(context).edit()
            answered(context).all.forEach { (k, v) ->
                if ((v as? Long ?: 0L) < now - ANSWERED_KEEP_MS) edit.remove(k)
            }
            doseIds.forEach { edit.putLong(it.toString(), now) }
            if (!edit.commit()) {
                android.util.Log.e("DoseKeeper/Activity", "couldn't persist answered doses")
                return false
            }
            return true
        }

        /**
         * The dose's alarm fired or is ringing (re-armed, a new dose reusing the id after a
         * restore, a ring Android restarted): it's due, so no screen may hide it. Only the
         * answered marker is cleared here -- a SNOOZE record suppresses a ring only until
         * the deadline saved with it, and this runs at/after that deadline (the snooze's
         * own ring), so it no longer counts here: the ring shows and, after a reboot,
         * comes back. A record without a deadline -- a stale copy, e.g. in the credential
         * prefs, which can't be written while the device is locked -- never hides a ring.
         */
        /**
         * True when the removal committed. Callers on the fire path must treat false as
         * "the old answered marker may still be on disk": SharedPreferences exposes the
         * removal in memory even when the disk write failed, and after a reboot that
         * stale marker would make the ringing store reject the ring. So a false result
         * must keep the reboot-registry entry (see AlarmReceiver.recordFired).
         */
        fun dueAgain(context: Context, doseId: Long): Boolean {
            // commit, not apply: a kill before an apply() write lands would leave the old
            // answer on disk, and after a reboot the ringing store would drop the dose as
            // answered and rearmAll would not bring the ring back. AlarmReceiver calls
            // this before it starts the ring; the write is a few ms against a 10 s budget.
            if (!answered(context).edit().remove(doseId.toString()).commit()) {
                android.util.Log.e("DoseKeeper/Activity", "couldn't clear the answered marker for dose $doseId")
                return false
            }
            return true
        }

        /**
         * True when [dose] was answered. The answered marker is presence-checked, not
         * time-compared: the wall clock can move backward between the ring and the answer,
         * and the marker is durably cleared by dueAgain() on every fire, so its presence
         * already means "answered since this dose last fired". Unknown ring start (0) is
         * still never hidden by a pending_action record alone.
         */
        private fun isAnswered(
            context: Context,
            dose: AlarmService.Due,
            now: Long = System.currentTimeMillis(),
        ): Boolean {
            if (answered(context).contains(dose.id.toString())) return true
            // The screen's own answers too: finishWith commits pending_action_* first, and
            // a kill before its answered-marker write lands must not let a rebuilt screen
            // re-offer (and Snooze re-arm) a dose this screen already answered. Those
            // records survive fires until Dart acks them, so they need the ring-start
            // comparison -- an action at/after this ring began answered this ring.
            // A SNOOZE record counts only until the deadline saved with it: it suppresses
            // the ring it replaced while the snooze is pending (a kill between the two
            // writes in finishWith), but the snooze's own ring must show once the deadline
            // passes, and a record without a deadline -- from before it was saved, or a
            // stale copy in the other prefs file -- never hides a ring. Both copies are
            // read, like RingingDoseStore.wasAnsweredForThisRing: a failed migration must
            // not hide one.
            if (dose.triggerAt <= 0) return false
            val actionKey = "pending_action_${dose.id}"
            val actionAtKey = "pending_action_at_${dose.id}"
            val snoozeUntilKey = "pending_action_snooze_until_${dose.id}"
            val copies = mutableListOf(DeviceStorage.prefs(context, BootReceiver.PREFS))
            if (DeviceStorage.isUnlocked(context)) {
                copies += context.getSharedPreferences(BootReceiver.PREFS, Context.MODE_PRIVATE)
            }
            return copies.any {
                when (val action = it.getString(actionKey, null)) {
                    null -> false
                    PendingAction.SNOOZE.name -> {
                        val until = it.getLong(snoozeUntilKey, Long.MIN_VALUE)
                        until != Long.MIN_VALUE &&
                            it.getLong(actionAtKey, Long.MIN_VALUE) >= dose.triggerAt &&
                            now < until
                    }
                    else -> it.getLong(actionAtKey, Long.MIN_VALUE) >= dose.triggerAt
                }
            }
        }

        /** Dose id -> when it was answered elsewhere. Its own file: Dart drains BootReceiver.PREFS. */
        private fun answered(context: Context) =
            DeviceStorage.prefs(context, "dosekeeper_answered_doses")

        private const val KEY_OPENED_AT = "opened_at"
        private const val ANSWERED_KEEP_MS = 2 * 24 * 60 * 60 * 1000L
    }
}
