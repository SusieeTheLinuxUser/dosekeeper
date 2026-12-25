package dev.susiee.dosekeeper

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.Log

/**
 * Fires at dose time. Does as little as possible here -- a BroadcastReceiver gets 60 s
 * before the system kills it (10 s with FLAG_RECEIVER_FOREGROUND, see docs/alarms.md), so
 * all it does is hand off to the foreground service that actually rings.
 */
class AlarmReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val doseId = intent.getLongExtra(AlarmScheduler.EXTRA_DOSE_ID, -1L)
        Log.i(TAG, "alarm fired for dose $doseId")

        // A boot retry or inexact delivery can cross expiry after scheduling.
        // Check before clearing answers or dispatching either presentation path.
        val due = AlarmService.dueFrom(intent)
        if (AlarmScheduler.suppressSnooze(
                context, doseId, due.triggerAt, due.snoozedUntil, System.currentTimeMillis(),
            )
        ) {
            AlarmScheduler.forget(context, doseId)
            BackgroundSync.request(context, delayMs = RING_FIRST_DELAY_MS)
            return
        }
        if (AlarmScheduler.answeredOnItsWay(context, intent)) {
            Log.i(TAG, "dose $doseId was answered while its alarm was on its way")
            // No forget(): by now the registry can hold the snooze that replaced this alarm.
            BackgroundSync.request(context, delayMs = RING_FIRST_DELAY_MS)
            return
        }

        recordFired(context, intent)

        val serviceIntent = Intent(context, AlarmService::class.java).apply {
            action = AlarmService.ACTION_RING
            putExtras(intent)
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(serviceIntent)
            } else {
                context.startService(serviceIntent)
            }
        } catch (e: IllegalStateException) { // ForegroundServiceStartNotAllowedException
            Log.w(TAG, "can't start the ringing service from the background", e)
            AlarmService.notifyInstead(context, due)
        }

        // Ring first: nothing may delay it, so the sync that tops the horizon up waits
        // a few seconds. Doses are at whole minutes anyway, so a sync a few seconds
        // after one can't straddle the next. No goAsync() here: Android holds this app's
        // next broadcast until this one finishes, which rang a second dose due at the
        // same moment 3 s late (seen on Android 16). The ringing service keeps the
        // process alive instead.
        BackgroundSync.request(context, delayMs = RING_FIRST_DELAY_MS)
    }

    companion object {
        private const val TAG = "DoseKeeper/Receiver"
        private const val RING_FIRST_DELAY_MS = 3_000L
        const val KEY_FIRED_PREFIX = "fired_at_"

        /**
         * Everything the fire must leave behind durably, before the ring is started:
         * the fired record, the ringing-store entry, then the registry removal last --
         * and only once the store write has committed AND the old answered marker was
         * durably cleared. A reboot or package replace landing anywhere in between finds
         * the dose in the registry (until forget) or in the ringing store (after), so
         * rearmAll re-arms it; forgetting after a FAILED write would leave a window
         * where it is in neither and the ring is lost for good.
         */
        internal fun recordFired(context: Context, intent: Intent) {
            val doseId = intent.getLongExtra(AlarmScheduler.EXTRA_DOSE_ID, -1L)

            // Record that the OS actually delivered this broadcast, before anything else
            // that could go wrong (service start failing, ringing failing, the app crashing).
            // This is the ground truth for "did the alarm really fire" -- without it, a dose
            // that's still "skipped"/"missed" hours later is ambiguous: did the alarm never
            // ring (a real bug, the exact failure mode this app exists to catch), or did it
            // ring and get ignored/dealt with later (not a bug at all)? Recorded here, first,
            // so the answer survives even if everything downstream fails. commit, not apply:
            // a kill within apply()'s ~100 ms write window would lose it.
            // Before first unlock Dart can't drain the event. A snooze or reboot
            // must preserve the first delivery time, like setDoseFiredAt in SQLite.
            val prefs = DeviceStorage.prefs(context, BootReceiver.PREFS)
            val key = "$KEY_FIRED_PREFIX$doseId"
            val first = prefs.getLong(key, System.currentTimeMillis())
            if (!prefs.edit().putLong(key, first).commit()) {
                Log.e(TAG, "couldn't persist the fired record for dose $doseId")
            }
            // due now: an alarm screen must list it. Its commit result matters too: a
            // FAILED removal leaves the old answered marker on disk (the in-memory copy
            // changes anyway), and after a reboot that stale marker would make the
            // ringing store reject the saved ring -- so the registry entry stays then.
            val answerCleared = AlarmActivity.dueAgain(context, doseId)
            // The ring's durable record lands before the registry entry goes (see above).
            // readdDurable, not a plain readd: a dose already answered for this ring, or
            // past the missed grace, must not come back through a reboot. If the store
            // write FAILED, the registry entry stays -- a reboot before a later successful
            // write must still find the dose there, so rearmAll can re-arm the ring.
            // The service starts either way (onReceive below): the ring now never waits
            // on storage.
            val stored = RingingDoseStore(context).readdDurable(AlarmService.dueFrom(intent))
            if (stored && answerCleared) {
                AlarmScheduler.forget(context, doseId) // fired: nothing left to re-arm after a reboot
            } else {
                Log.e(
                    TAG,
                    "couldn't durably record dose $doseId (store write ok=$stored, answer cleared ok=$answerCleared); " +
                        "keeping its registry entry so a reboot can still re-arm it",
                )
            }
        }
    }
}
