package dev.susiee.dosekeeper

import android.content.Context
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject

/**
 * Process-wide flag: the last ringing-store write's commit failed, so the in-memory
 * set is ahead of disk and a later read sees entries no reboot would. readdLocked
 * retries the commit before reporting durable success. Internal so tests can reset it.
 */
internal var ringingStoreUncommitted = false

/** Durable set of doses still ringing: in AlarmService, or on its fallback notification. */
internal class RingingDoseStore(context: Context) {
    private val context = context.applicationContext

    /**
     * Loads the set. Drops doses answered since their ring began, and doses past the
     * missed-dose grace: a ring cut off by a force-stop or reboot leaves its entry behind,
     * and the next dose's alarm screen must not list (and let Taken/Snooze) a dose from
     * days ago. Past the grace it's missed, and the missed-dose notification has it.
     */
    fun restore(now: Long = System.currentTimeMillis()): List<AlarmService.Due> = synchronized(lock) {
        val saved = read()
        val active = saved.filterNot { wasAnsweredForThisRing(it, now) || isMissed(it, now) }
        if (active != saved) write(active)
        active
    }

    /**
     * A ring Android redelivered after killing the process (START_REDELIVER_INTENT). It
     * rings even if the set lost it (a failed write, an unreadable file): silence is the
     * worst outcome. Only a dose answered since its ring began, or already missed, stays off.
     */
    fun readd(dose: AlarmService.Due, now: Long = System.currentTimeMillis()): List<AlarmService.Due> =
        synchronized(lock) { readdLocked(dose, now).first }

    /**
     * [readd] that also reports whether the durable write landed ([Pair.second]).
     * AlarmReceiver.recordFired forgets the registry entry only when it did: a failed
     * store write must not leave the dose in neither store, or a reboot before a later
     * successful write loses the ring for good (rearmAll re-arms from the registry).
     * A dose already in the store -- or deliberately suppressed (answered for this
     * ring, or past the missed grace) -- needs no write and counts as durable.
     */
    fun readdDurable(dose: AlarmService.Due, now: Long = System.currentTimeMillis()): Boolean =
        synchronized(lock) { readdLocked(dose, now).second }

    private fun readdLocked(dose: AlarmService.Due, now: Long): Pair<List<AlarmService.Due>, Boolean> {
        val active = restore(now)
        // A restart mid-snooze may leave the preceding ring in the store. A
        // newer deadline supersedes it, but a stale redelivery must never undo it.
        val existing = active.firstOrNull { it.id == dose.id }
        if (existing != null && dose.snoozedUntil > existing.snoozedUntil &&
            !wasAnsweredForThisRing(dose, now) && !isMissed(dose, now)
        ) {
            val updated = active.map { if (it.id == dose.id) dose else it }
            return updated to write(updated)
        }
        if (existing != null || wasAnsweredForThisRing(dose, now) || isMissed(dose, now)) {
            // Already known (or deliberately off). But "in the in-memory set" is not
            // "on disk": a previous write() may have failed its commit, leaving memory
            // ahead of disk. Retry the commit of the current set before calling it
            // durable -- otherwise recordFired would forget the registry entry and a
            // reboot would find the dose in neither store.
            return active to (if (ringingStoreUncommitted) write(active) else true)
        }
        val updated = active + dose
        return updated to write(updated)
    }

    /**
     * Unknown ring time (0) never counts as missed or answered: it rings. The grace
     * counts from the later of the dose time and a snooze's deadline, so a snooze
     * ringing over 2 h after the dose (5 x 30 min) stays in the set while it rings.
     */
    private fun isMissed(dose: AlarmService.Due, now: Long) =
        dose.triggerAt in 1 until now - AlarmScheduler.LATE_RING_WINDOW_MS &&
            dose.snoozedUntil < now - AlarmScheduler.LATE_RING_WINDOW_MS

    fun add(dose: AlarmService.Due): List<AlarmService.Due> = synchronized(lock) {
        val active = restore().associateByTo(linkedMapOf()) { it.id }
        active[dose.id] = dose
        active.values.toList().also(::write)
    }

    fun remove(ids: LongArray): List<AlarmService.Due> = removeDurable(ids).first

    fun removeDurable(ids: LongArray): Pair<List<AlarmService.Due>, Boolean> = synchronized(lock) {
        val active = restore().filterNot { it.id in ids }
        active to write(active)
    }

    fun clear() = synchronized(lock) { write(emptyList()) }

    private fun read(): List<AlarmService.Due> {
        val raw = prefs.getString(KEY_ACTIVE, null) ?: return emptyList()
        return try {
            val array = JSONArray(raw)
            (0 until array.length()).mapNotNull { index ->
                val item = array.optJSONObject(index) ?: return@mapNotNull null
                val id = item.optLong("id", Long.MIN_VALUE)
                if (id == Long.MIN_VALUE) return@mapNotNull null
                AlarmService.Due(
                    id = id,
                    name = item.optString("name", "Medication"),
                    dosage = item.optString("dosage", ""),
                    triggerAt = item.optLong("triggerAt", 0L),
                    snoozedUntil = item.optLong("snoozedUntil", 0L),
                )
            }
        } catch (e: Exception) {
            Log.e(TAG, "couldn't read active ringing doses", e)
            emptyList()
        }
    }

    /**
     * True when the write committed. Callers on the ring-now path ignore it: a
     * persistence failure must never delay or prevent the alarm from ringing.
     * [ringingStoreUncommitted] remembers a failed commit, because SharedPreferences
     * still exposes the new value in memory -- a later "is it already stored?" check
     * must not mistake that for a durable write (see readdLocked).
     */
    private fun write(doses: List<AlarmService.Due>): Boolean {
        val array = JSONArray()
        doses.forEach { dose ->
            array.put(
                JSONObject()
                    .put("id", dose.id)
                    .put("name", dose.name)
                    .put("dosage", dose.dosage)
                    .put("triggerAt", dose.triggerAt)
                    .put("snoozedUntil", dose.snoozedUntil),
            )
        }
        if (!prefs.edit().putString(KEY_ACTIVE, array.toString()).commit()) {
            Log.e(TAG, "couldn't persist active ringing doses")
            ringingStoreUncommitted = true
            return false
        }
        ringingStoreUncommitted = false
        return true
    }

    private fun wasAnsweredForThisRing(dose: AlarmService.Due, now: Long): Boolean {
        if (dose.triggerAt <= 0) return false // unknown: any old answer would hide it
        val actionKey = "pending_action_${dose.id}"
        val actionAtKey = "pending_action_at_${dose.id}"
        val snoozeUntilKey = "pending_action_snooze_until_${dose.id}"
        val actions = mutableListOf(DeviceStorage.prefs(context, BootReceiver.PREFS))
        if (DeviceStorage.isUnlocked(context)) {
            actions += context.getSharedPreferences(BootReceiver.PREFS, Context.MODE_PRIVATE)
        }
        // A TAKEN/SKIPPED at or after this ring's start answered it. A SNOOZE record
        // counts only until the deadline saved with it: it suppresses the ring it
        // replaced while the snooze is pending (a kill between the action commit and
        // the answered-marker write in AlarmActivity.finishWith), but the snooze's own
        // ring must come back after the deadline -- and a record without a deadline
        // (from before it was saved, or a stale copy in the credential prefs, which
        // can't be written while locked) never hides a ring.
        val answeredByAction = actions.any { prefs ->
            when (prefs.getString(actionKey, null)) {
                null -> false
                "SNOOZE" -> {
                    val until = prefs.getLong(snoozeUntilKey, Long.MIN_VALUE)
                    until != Long.MIN_VALUE &&
                        prefs.getLong(actionAtKey, Long.MIN_VALUE) >= dose.triggerAt &&
                        now < until
                }
                else -> prefs.getLong(actionAtKey, Long.MIN_VALUE) >= dose.triggerAt
            }
        }
        if (answeredByAction) return true

        val answeredAt = DeviceStorage.prefs(context, ANSWERED_PREFS)
            .getLong(dose.id.toString(), Long.MIN_VALUE)
        return answeredAt >= dose.triggerAt
    }

    private val prefs get() = DeviceStorage.prefs(context, PREFS)

    private companion object {
        const val TAG = "DoseKeeper/Ringing"
        const val PREFS = "dosekeeper_ringing_doses"
        const val KEY_ACTIVE = "active"
        const val ANSWERED_PREFS = "dosekeeper_answered_doses"
        val lock = Any()
    }
}
