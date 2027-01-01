package dev.susiee.dosekeeper

import android.content.Context
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * The method-channel calls a background sync needs (see BackgroundSync): everything
 * DoseScheduler.sync() can invoke. They live here, not in MainActivity, so a headless
 * FlutterEngine -- started while the app is closed, with no activity -- can serve the
 * exact same Dart code path as the foreground app. Returns true when the call was one
 * of these (handled or errored), false so the caller's own `when` can take it.
 */
object AlarmChannel {

    fun handle(context: Context, call: MethodCall, result: MethodChannel.Result): Boolean {
        when (call.method) {
            "scheduleDose" -> {
                val doseId = (call.argument<Number>("doseId")!!).toLong()
                val triggerAt = (call.argument<Number>("triggerAt")!!).toLong()
                // Earlier than triggerAt for a late arm (a dose that came due minutes ago,
                // e.g. after a time-zone jump east): the 2 h grace counts from the dose.
                val ringStart = call.argument<Number>("ringStart")?.toLong() ?: triggerAt
                // Sync read this dose as upcoming, then its alarm fired while sync was
                // still running: a fired record already exists for it. Arming the now-past
                // time would ring it a second time at once -- so count it as done. Both
                // copies, like FiredAlarmEvents.read: a record surviving only in the
                // retained credential copy must still stop the re-arm. Unless the dose must ring
                // again (its answer was taken back): that record is then of its earlier ring,
                // and "done" would leave it silent while the app says its alarm is on.
                val ringAgain = call.argument<Boolean>("ringAgain") == true
                val keepAlarm = !ringAgain && FiredAlarmEvents.hasFired(context, doseId) &&
                    ringStart <= System.currentTimeMillis()
                // Another sync may have retried this dose and the user snoozed it.
                // Keep its deadline, but arm it again: cancellation can remove the
                // alarms and be interrupted before it clears the saved deadline.
                val snoozeEnd = if (ringAgain) {
                    runCatching { AlarmScheduler.snoozedUntil(context, doseId) }
                        .getOrNull()?.takeIf { it > System.currentTimeMillis() }
                } else null
                result.success(
                    keepAlarm ||
                        AlarmScheduler.schedule(
                            context = context,
                            doseId = doseId,
                            triggerAtMillis = snoozeEnd ?: triggerAt,
                            medName = call.argument<String>("medName") ?: "Medication",
                            dosage = call.argument<String>("dosage") ?: "",
                            ringStart = ringStart,
                            snoozedUntil = snoozeEnd ?: 0L,
                        ),
                )
            }

            "snoozedDoseIds" -> result.success(AlarmScheduler.snoozedDoseIds(context))

            "refreshSnooze" -> {
                AlarmScheduler.refreshSnooze(
                    context, call.argument<Number>("doseId")!!.toLong(),
                    call.argument<String>("medName")!!, call.argument<String>("dosage")!!,
                )
                result.success(true)
            }

            "cancelDose" -> {
                if (AlarmScheduler.cancel(context, call.argument<Number>("doseId")!!.toLong())) {
                    result.success(true)
                } else {
                    result.error("cancel_failed", "Could not save alarm cancellation", null)
                }
            }

            /**
             * For a dose that was moved after its alarm got lost. If that one has been set again, it still rings.
             * Not for a dose that did ring, which the sync may not know yet: a snooze needs its second alarm.
             */
            "cancelSecondAlarm" -> {
                val doseId = call.argument<Number>("doseId")!!.toLong()
                // Another sync can already have saved and cleared the fired event.
                // Keep the spare if the alarm is snoozed or its record is unreadable.
                if (!FiredAlarmEvents.hasFired(context, doseId) &&
                    runCatching { AlarmScheduler.snoozedUntil(context, doseId) }.getOrNull() == 0L
                ) {
                    AlarmScheduler.cancelSecond(context, doseId)
                }
                result.success(true)
            }

            /** Outcomes the native alarm screen recorded while Dart wasn't running. */
            "readPendingActions" -> {
                val copies = listOf(
                    DeviceStorage.prefs(context, BootReceiver.PREFS),
                    context.getSharedPreferences(BootReceiver.PREFS, Context.MODE_PRIVATE),
                )
                val latest = mutableMapOf<Long, Pair<String, Long>>()
                copies.forEach { prefs ->
                    prefs.all.forEach { (key, value) ->
                        if (key.startsWith("pending_action_") && !key.startsWith("pending_action_at_")) {
                            val doseId = key.removePrefix("pending_action_").toLongOrNull() ?: return@forEach
                            val at = prefs.getLong("pending_action_at_$doseId", 0L)
                            if (at >= (latest[doseId]?.second ?: Long.MIN_VALUE)) {
                                latest[doseId] = (value as? String ?: "TAKEN") to at
                            }
                        }
                    }
                }
                result.success(latest.map { (doseId, action) ->
                    mapOf("doseId" to doseId, "action" to action.first, "at" to action.second)
                })
            }

            /**
             * The database has this outcome, so the record can go. Not removed on read: a
             * sync dying in between (it can run with no screen open) would lose a Taken,
             * and a dose shown as missed can get taken twice. Only if it's still the same
             * record: the user may have answered again since it was read.
             */
            "ackPendingAction" -> {
                val doseId = (call.argument<Number>("doseId")!!).toLong()
                val at = (call.argument<Number>("at")!!).toLong()
                val prefs = DeviceStorage.prefs(context, BootReceiver.PREFS)
                val copies = listOf(prefs, context.getSharedPreferences(BootReceiver.PREFS, Context.MODE_PRIVATE))
                // Finish a cancellation interrupted after saving Taken/Skip. Once
                // acknowledged, the receiver can no longer see that answer. Match
                // readPendingActions (latest timestamp, second copy wins ties).
                val timeKey = "pending_action_at_$doseId"
                val latest = DeviceStorage.latestAction(context, doseId)
                if (latest.getLong(timeKey, Long.MIN_VALUE) == at) {
                    when (latest.getString("pending_action_$doseId", null)) {
                        OutstandingNotifier.ACTION_TAKEN, OutstandingNotifier.ACTION_SKIPPED -> {
                            if (!AlarmScheduler.cancel(context, doseId)) {
                                // Keep the answer for reboot suppression and the next sync.
                                result.error("cancel_failed", "Could not save alarm cancellation", null)
                                return true
                            }
                        }
                    }
                }
                copies.forEach { copy ->
                    // Clear superseded copies too, or the next sync replays the old answer.
                    if (copy.getLong(timeKey, Long.MAX_VALUE) <= at) {
                        copy.edit()
                            .remove("pending_action_$doseId")
                            .remove("pending_action_at_$doseId")
                            .remove("pending_action_snooze_until_$doseId")
                            .apply()
                    }
                }
                result.success(true)
            }

            /**
             * When each alarm actually fired, per AlarmReceiver.KEY_FIRED_PREFIX.
             * Independent of readPendingActions: that records what the user *did*
             * about an alarm, this records whether the alarm *happened* at all --
             * the distinction that makes a missed dose attributable instead of a
             * mystery.
             */
            "readFiredEvents" -> {
                result.success(FiredAlarmEvents.read(context))
            }

            "ackFiredEvent" -> {
                result.success(
                    FiredAlarmEvents.ack(
                        context,
                        (call.argument<Number>("doseId")!!).toLong(),
                        (call.argument<Number>("firedAt")!!).toLong(),
                    ),
                )
            }

            /** An overdue dose exists -- show/update the reminder. */
            "updateOutstandingNotification" -> {
                OutstandingNotifier.show(
                    context,
                    title = call.argument<String>("title") ?: "Missed dose",
                    text = call.argument<String>("text") ?: "",
                    shownAt = call.argument<Number>("shownAt")?.toLong() ?: 0L,
                    // Exactly one missed dose: the notification gets Taken/Skip buttons.
                    doseId = call.argument<Number>("doseId")?.toLong(),
                )
                result.success(true)
            }

            /** Doses overdue by this time were swiped away by the user; 0 if none. */
            "outstandingDismissedThrough" -> {
                result.success(
                    DeviceStorage.prefs(context, BootReceiver.PREFS)
                        .getLong(OutstandingNotifier.KEY_DISMISSED_THROUGH, 0L),
                )
            }

            /** What the home-screen widget shows from now on. */
            "updateWidget" -> {
                NextDoseWidget.update(context, call.arguments()!!)
                result.success(true)
            }

            /** No more overdue doses -- clear the reminder. */
            "clearOutstandingNotification" -> {
                OutstandingNotifier.clear(context)
                result.success(true)
            }

            else -> return false
        }
        return true
    }
}

/** Fired records stay native until the database confirms each one was saved. */
internal object FiredAlarmEvents {
    /** True if either prefs copy holds a fired record for [doseId]. */
    fun hasFired(context: Context, doseId: Long): Boolean {
        val key = "${AlarmReceiver.KEY_FIRED_PREFIX}$doseId"
        return copies(context).any { it.contains(key) }
    }

    fun read(context: Context): List<Map<String, Any>> {
        val latest = mutableMapOf<Long, Long>()
        copies(context).forEach { prefs ->
            prefs.all.forEach { (key, value) ->
                val doseId = key.removePrefix(AlarmReceiver.KEY_FIRED_PREFIX).toLongOrNull()
                    ?.takeIf { key.startsWith(AlarmReceiver.KEY_FIRED_PREFIX) }
                if (doseId != null && value is Long) {
                    val previous = latest[doseId]
                    if (previous == null || value < previous) latest[doseId] = value
                }
            }
        }
        return latest.map { (doseId, firedAt) -> mapOf("doseId" to doseId, "firedAt" to firedAt) }
    }

    fun ack(context: Context, doseId: Long, firedAt: Long): Boolean {
        val key = "${AlarmReceiver.KEY_FIRED_PREFIX}$doseId"
        var found = false
        for (prefs in copies(context)) {
            if (prefs.getLong(key, Long.MIN_VALUE) != firedAt) continue
            found = true
            if (!prefs.edit().remove(key).commit()) return false
        }
        return found
    }

    private fun copies(context: Context) = listOf(
        DeviceStorage.prefs(context, BootReceiver.PREFS),
        context.getSharedPreferences(BootReceiver.PREFS, Context.MODE_PRIVATE),
    )
}
