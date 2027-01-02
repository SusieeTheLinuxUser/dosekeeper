package dev.susiee.dosekeeper

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.Log
import org.json.JSONObject

/**
 * Schedules dose alarms.
 *
 * Uses setAlarmClock() rather than setExact*(): it is the only alarm API Android treats
 * as a genuine user-facing alarm clock. It is exempt from Doze, survives App Standby
 * buckets, and shows the alarm icon in the status bar. Aggressive OEM battery managers
 * (ColorOS in particular) will happily kill everything else.
 */
object AlarmScheduler {
    private const val REGISTRY = "dosekeeper_armed_alarms"
    internal const val LATE_RING_WINDOW_MS = 2 * 60 * 60 * 1000L // = Dose.missedAfter
    private const val BOOT_RING_DELAY_MS = 10 * 1000L
    private const val LAST_SECONDS_MS = 6 * 1000L // Android's 5, and one for a slow phone: see schedule
    private const val AGAIN_AFTER_MS = 3 * 60 * 1000L // see schedule
    private const val AGAIN_DAYS_MS = 2 * 24 * 60 * 60 * 1000L

    private const val FIRE = "dev.susiee.dosekeeper.ALARM_FIRE"
    private const val FIRE_SPARE = "dev.susiee.dosekeeper.ALARM_FIRE_SPARE"
    private const val FIRE_AGAIN = "dev.susiee.dosekeeper.ALARM_FIRE_AGAIN"

    const val EXTRA_DOSE_ID = "doseId"
    const val EXTRA_MED_NAME = "medName"
    const val EXTRA_DOSAGE = "dosage"
    const val EXTRA_TRIGGER_AT = "triggerAt"
    const val EXTRA_SNOOZED_UNTIL = "snoozedUntil"
    private const val EXTRA_ARMED_AT = "armedAt" // when it goes off, or a later answer: see answeredOnItsWay

    private fun broadcast(context: Context, doseId: Long, fire: String, flags: Int): PendingIntent? {
        val intent = Intent(context, AlarmReceiver::class.java).apply {
            action = fire
        }
        return PendingIntent.getBroadcast(context, doseId.toInt(), intent, flags)
    }

    /**
     * False if Android refused the alarm: it is not armed, and not recorded as armed.
     * [ringStart]: when the dose became due, if earlier (a re-arm after a reboot). The 2 h
     * missed grace counts from it, so a reboot can't restart that clock.
     */
    fun schedule(
        context: Context,
        doseId: Long,
        triggerAtMillis: Long,
        medName: String,
        dosage: String,
        ringStart: Long = triggerAtMillis,
        snoozedUntil: Long = 0L, // a snooze's deadline: see AlarmService.Due.snoozedUntil
    ): Boolean {
        val am = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val sameRing = setFor(context, doseId, ringStart, snoozedUntil)
        val already = sameRing?.optLong("armedAt")?.takeIf { it > System.currentTimeMillis() }
        val ringAt = minOf(triggerAtMillis, already ?: triggerAtMillis)
        // Android sets no alarm less than 5 s ahead. Set again in its last seconds, it would come 5 s later each
        // time, so leave it alone then. A restart can have deleted it, though, so set a spare next to it. If both
        // go off, the second one finds a dose that already rings, or was answered.
        val spare = already != null && already < System.currentTimeMillis() + LAST_SECONDS_MS

        // A clock set back since an answer must not silence an Undo.
        val fireIntent = fireIntent(
            context, doseId, medName, dosage, ringStart, snoozedUntil,
            maxOf(ringAt, AlarmActivity.answeredAt(context, doseId)),
        )
        fun operation(fire: String) = PendingIntent.getBroadcast(
            context,
            doseId.toInt(),
            Intent(fireIntent).setAction(fire),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val first = operation(FIRE) // also for an alarm that is left alone: this gives it a new name or dosage
        val operation = if (spare) operation(FIRE_SPARE) else first

        // Tapping the status-bar alarm icon opens the app.
        val showIntent = PendingIntent.getActivity(
            context,
            doseId.toInt(),
            Intent(context, MainActivity::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        try {
            try {
                am.setAlarmClock(AlarmManager.AlarmClockInfo(ringAt, showIntent), operation)
            } catch (e: SecurityException) {
                // "Alarms & reminders" is off (Android 12, where it can be turned off). Throwing here
                // stopped the whole sync, so no dose got an alarm and the Today warning never showed.
                // An inexact alarm needs no permission. It can ring late (in deep sleep, by an hour or more), but
                // late beats silent. Android 12 may also refuse to start AlarmService for it: see notifyInstead.
                am.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, ringAt, operation)
            }
        } catch (e: RuntimeException) {
            // E.g. IllegalStateException at Android's per-app alarm limit (~500). Thrown on, one
            // refused alarm would stop every alarm after it: the rest of the sync (and Today stuck
            // loading), or the rest of a reboot re-arm. So skip this one and tell the caller.
            Log.e("DoseKeeper/Scheduler", "couldn't arm the alarm for dose $doseId", e)
            return false
        }
        // A snooze or a new time replaces the ring before it, so that one's spare goes too. The same ring keeps
        // its spare: after a restart in the last seconds nothing else is left.
        if (sameRing == null) disarm(context, doseId, FIRE_SPARE)
        // Android 14+ throws an alarm away when the app takes over 10 s to start, so a second one follows. A dose that
        // rings by then rings on, and an answer has cancelled it. Not sooner than 3 minutes: after two crashes within
        // 2 (deep sleep doesn't count), Android gives the app no more alarms until the user opens it. Only for the
        // next 2 days: Android allows 500 alarms per app, and normally a sync comes that often. The first alarm
        // counts, so a refused second one is no failure.
        disarm(context, doseId, FIRE_AGAIN)
        if (ringAt < System.currentTimeMillis() + AGAIN_DAYS_MS) try {
            am.setAlarmClock(AlarmManager.AlarmClockInfo(ringAt + AGAIN_AFTER_MS, showIntent), operation(FIRE_AGAIN))
        } catch (e: RuntimeException) {
            Log.w("DoseKeeper/Scheduler", "no second alarm for dose $doseId", e)
        }
        remember(context, doseId, ringAt, ringStart, medName, dosage, snoozedUntil) // rearmAll re-arms from it
        return true
    }

    private fun fireIntent(
        context: Context, doseId: Long, medName: String, dosage: String,
        ringStart: Long, snoozedUntil: Long, armedAt: Long,
    ) = Intent(context, AlarmReceiver::class.java).apply {
        putExtra(EXTRA_DOSE_ID, doseId)
        putExtra(EXTRA_MED_NAME, medName)
        putExtra(EXTRA_DOSAGE, dosage)
        putExtra(EXTRA_TRIGGER_AT, ringStart)
        putExtra(EXTRA_SNOOZED_UNTIL, snoozedUntil)
        putExtra(EXTRA_ARMED_AT, armedAt)
    }

    internal fun snoozedDoseIds(context: Context): List<Long> {
        val now = System.currentTimeMillis()
        return registry(context).all.mapNotNull { (key, value) ->
            val entry = runCatching { JSONObject(value as String) }.getOrNull()
            if (entry != null && entry.optLong("snoozedUntil") > now) key.toLongOrNull() else null
        }
    }

    /** Only the label changes. Even setting the same alarm again can delay it in its last seconds. */
    internal fun refreshSnooze(context: Context, doseId: Long, medName: String, dosage: String) {
        // Taken, another snooze or the alarm itself can have got here since Dart asked for ids.
        val saved = registry(context).getString(doseId.toString(), null) ?: return
        val entry = JSONObject(saved)
        val now = System.currentTimeMillis()
        val end = entry.optLong("snoozedUntil")
        if (end <= now) return
        if (entry.optString("medName") == medName && entry.optString("dosage") == dosage) return
        val start = entry.getLong("triggerAt")
        val armedAt = entry.getLong("armedAt")
        if (armedAt <= now || suppressSnooze(context, doseId, start, end, now)) return

        // Preserve the original ring start even if a flight moved the dose in SQLite.
        // Never set, cancel or replace an alarm, even if only its reboot record survives.
        val intent = fireIntent(
            context, doseId, medName, dosage, start, end,
            maxOf(armedAt, AlarmActivity.answeredAt(context, doseId)),
        )
        val lookup = PendingIntent.FLAG_NO_CREATE or PendingIntent.FLAG_IMMUTABLE
        var updated = false
        for (fire in listOf(FIRE, FIRE_SPARE, FIRE_AGAIN)) {
            if (broadcast(context, doseId, fire, lookup) == null) continue
            PendingIntent.getBroadcast(
                context, doseId.toInt(), Intent(intent).setAction(fire),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            updated = true
        }
        if (updated) remember(context, doseId, armedAt, start, medName, dosage, end)
    }

    /**
     * What this same ring is already set for. While that is still ahead, setting it again must not make it later:
     * restart messages and syncs ask for 10 s from then. Any app can send us some of those messages, and with
     * one every few seconds no dose ever rang. A snooze or a new time is another ring.
     */
    private fun setFor(context: Context, doseId: Long, ringStart: Long, snoozedUntil: Long): JSONObject? =
        runCatching { registry(context).getString(doseId.toString(), null)?.let(::JSONObject) }.getOrNull()
            ?.takeIf { it.optLong("triggerAt") == ringStart && it.optLong("snoozedUntil") == snoozedUntil }

    fun cancel(context: Context, doseId: Long): Boolean {
        val disarmed = disarm(context, doseId)
        return AlarmService.cancelFallback(context, doseId) && disarmed
    }

    /** Only the second alarm (see schedule). The first one still rings. */
    fun cancelSecond(context: Context, doseId: Long) = disarm(context, doseId, FIRE_AGAIN)

    /** Cancels the alarm only. A fallback notification that's ringing keeps ringing. */
    fun disarm(context: Context, doseId: Long): Boolean {
        disarm(context, doseId, FIRE)
        disarm(context, doseId, FIRE_SPARE)
        disarm(context, doseId, FIRE_AGAIN)
        return forget(context, doseId)
    }

    private fun disarm(context: Context, doseId: Long, fire: String) {
        val am = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        broadcast(context, doseId, fire, PendingIntent.FLAG_NO_CREATE or PendingIntent.FLAG_IMMUTABLE)
            ?.let { am.cancel(it); it.cancel() }
    }

    // --- surviving a reboot ---
    //
    // Android deletes every app's alarms when the phone restarts. The schedule itself
    // lives in Dart's database, but Dart only runs when the app is opened -- so before
    // this, a reboot (an overnight OS update, the battery dying and being recharged)
    // left NO alarms armed until the user happened to open the app: the 07:00 dose
    // would silently never ring. So every armed alarm is also recorded here, natively,
    // and BootReceiver re-arms them straight from this list without needing Dart.
    // Device-protected (DeviceStorage), so that works before the first unlock too.

    private fun registry(context: Context) =
        DeviceStorage.prefs(context, REGISTRY)

    /**
     * [armedAt] is when the alarm is set to fire (a snooze's deadline); [ringStart] is
     * when the dose became due (the 2 h missed grace counts from it). Both are stored:
     * a reboot during a snooze must re-arm at the deadline, not at the original trigger
     * time, while the grace still counts from the dose.
     */
    private fun remember(
        context: Context,
        doseId: Long,
        armedAt: Long,
        ringStart: Long,
        medName: String,
        dosage: String,
        snoozedUntil: Long,
    ) {
        val entry = JSONObject()
            .put("armedAt", armedAt)
            .put("snoozedUntil", snoozedUntil)
            .put("triggerAt", ringStart)
            .put("medName", medName)
            .put("dosage", dosage)
        // commit, not apply: apply writes about 100 ms later. Snooze commits its SNOOZE
        // record right after this, and Dart never re-arms a snooze, so a power cut in
        // between lost the snooze for good after the reboot. Every sync re-arms every dose,
        // so an unchanged entry skips the write (commits block the calling thread).
        val prefs = registry(context)
        val key = doseId.toString()
        val json = entry.toString()
        val before = prefs.getString(key, null)
        if (before == json) return
        if (!prefs.edit().putString(key, json).commit()) {
            // commit() changes the in-memory copy even when the disk write fails. Put it
            // back, or the check above would skip every retry and a reboot would lose it.
            prefs.edit().apply { if (before == null) remove(key) else putString(key, before) }.apply()
            Log.e("DoseKeeper/Scheduler", "couldn't save the alarm for dose $doseId for a reboot")
        }
    }

    /**
     * The alarm is no longer armed: it fired, or was cancelled. Commits, not applies, so a
     * reboot right after can't re-arm a cancelled dose.
     */
    fun forget(context: Context, doseId: Long): Boolean {
        if (!registry(context).edit().remove(doseId.toString()).commit()) {
            Log.e("DoseKeeper/Scheduler", "couldn't remove the alarm for dose $doseId from the reboot registry")
            return false
        }
        return true
    }

    /** The end of a dose's snooze, also while it rings after it. Zero without one. */
    internal fun snoozedUntil(context: Context, doseId: Long): Long =
        registry(context).getString(doseId.toString(), null)
            ?.let { JSONObject(it).optLong("snoozedUntil", 0L) }
            ?: RingingDoseStore(context).snoozedUntil(doseId)

    /**
     * True when the dose was answered or cancelled after [alarm] went off, but before it reached the app.
     * Android can be that slow (18 s seen, after a restart), and an alarm it has sent can't be cancelled any
     * more. An answer from before that is about an earlier ring, and this alarm must ring: it ends a snooze,
     * or was set after an Undo. So must one that an older version armed, which has no such time.
     */
    internal fun answeredOnItsWay(context: Context, alarm: Intent): Boolean =
        AlarmActivity.answeredAt(context, alarm.getLongExtra(EXTRA_DOSE_ID, -1L)) >
            alarm.getLongExtra(EXTRA_ARMED_AT, Long.MAX_VALUE)

    // A restart can interrupt cancellation after the answer was committed. The
    // answered marker alone is ambiguous here because Snooze also writes it.
    internal fun suppressSnooze(
        context: Context, id: Long, start: Long, deadline: Long, now: Long,
    ): Boolean {
        if (deadline <= 0L) return false
        if (maxOf(start, deadline) < now - LATE_RING_WINDOW_MS) return true
        val prefs = DeviceStorage.latestAction(context, id)
        return when (prefs.getString("pending_action_$id", null)) {
            OutstandingNotifier.ACTION_TAKEN, OutstandingNotifier.ACTION_SKIPPED ->
                prefs.getLong("pending_action_at_$id", Long.MIN_VALUE) >= start
            else -> false
        }
    }

    /**
     * Re-arms everything that was armed before a reboot. A dose whose time passed while
     * the phone was off still rings, just late -- late beats never -- unless it is past
     * the app's missed-dose grace period (Dose.missedAfter in Dart), by which point it is
     * simply missed, and the app's missed-dose notification takes over.
     */
    fun rearmAll(context: Context, now: Long = System.currentTimeMillis()) {
        val stale = mutableListOf<String>()
        val rearmed = mutableSetOf<Long>()
        for ((key, value) in registry(context).all) {
            val doseId = key.toLongOrNull()
            val entry = (value as? String)?.let { runCatching { JSONObject(it) }.getOrNull() }
            // triggerAt is the ring start (the 2 h grace counts from it); armedAt is the
            // armed deadline (a snooze's). Entries from before armedAt existed use
            // triggerAt for both, which is what they always were.
            val triggerAt = entry?.optLong("triggerAt", 0L) ?: 0L
            val armedAt = entry?.optLong("armedAt", triggerAt) ?: triggerAt
            // Match RingingDoseStore: a real snooze can come due while the phone
            // is off. A boot retry also moves armedAt, but must never renew grace.
            val snoozedUntil = entry?.optLong("snoozedUntil", 0L) ?: 0L
            if (doseId != null && suppressSnooze(context, doseId, triggerAt, snoozedUntil, now)) {
                // Unlock can follow locked boot while its delayed alarm is still armed.
                disarm(context, doseId)
                continue
            }
            if (doseId == null || entry == null ||
                (snoozedUntil <= 0L && triggerAt < now - LATE_RING_WINDOW_MS && armedAt < now)
            ) {
                stale.add(key)
                continue
            }
            rearmed += doseId
            schedule(
                context,
                doseId,
                maxOf(armedAt, now + BOOT_RING_DELAY_MS), // a snooze re-arms at its deadline, not early
                entry.optString("medName", "Medication"),
                entry.optString("dosage", ""),
                ringStart = triggerAt,
                snoozedUntil = snoozedUntil,
            )
        }
        if (stale.isNotEmpty()) {
            val editor = registry(context).edit()
            stale.forEach { editor.remove(it) }
            editor.apply()
        }
        // Doses still ringing (unanswered) when the phone went off or the app was updated.
        // Their alarm fired, so the registry forgot them, and Android doesn't restart the
        // ringing service after either. Without this they never rang again. Same delay as
        // a late dose above; restore() leaves out answered and missed ones. Not one this
        // process still rings (BOOT_COMPLETED follows LOCKED_BOOT_COMPLETED): it needs no
        // second alarm.
        for (dose in RingingDoseStore(context).restore(now)) {
            if (dose.id in rearmed || AlarmService.isRinging(dose.id)) continue
            schedule(context, dose.id, now + BOOT_RING_DELAY_MS, dose.name, dose.dosage, ringStart = dose.triggerAt, snoozedUntil = dose.snoozedUntil)
        }
    }

    /** False on API 31-32 when the user has revoked exact-alarm access. */
    fun canScheduleExact(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return true
        val am = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        return am.canScheduleExactAlarms()
    }
}
