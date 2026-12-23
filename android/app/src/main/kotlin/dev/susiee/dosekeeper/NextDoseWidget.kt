package dev.susiee.dosekeeper

import android.app.AlarmManager
import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.util.Log
import android.widget.RemoteViews
import org.json.JSONArray
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/**
 * The home-screen widget: the next dose, or that today is done. It only shows. Answering a dose
 * stays in the app and the notifications, so a slip on the home screen can't log one.
 *
 * It never opens the database. Dart owns the schedule, and every DoseScheduler.sync() -- one
 * follows every change -- hands over the doses to show ([update]). Answers given on the alarm
 * screen or the missed-dose notification wait for the next sync, so those are read from where
 * they wait: a dose just taken must not show as due.
 *
 * Medicine names show on the home screen only, never on the lock screen (not_keyguard in
 * xml/next_dose_widget.xml). The doses are in ordinary storage, locked until the first unlock.
 */
class NextDoseWidget : AppWidgetProvider() {

    /**
     * Every broadcast means the same: draw it again. Android sends one when a widget is added,
     * after a restart (once unlocked), an app update, or a new time or time zone. The rest are
     * our own alarm from [redrawAt].
     */
    override fun onReceive(context: Context, intent: Intent) = refresh(context)

    /** What it says; [until] is when that stops being true, 0 if time doesn't change it. */
    private class Shown(val label: String, val headline: String, val detail: String, val until: Long)

    companion object {
        private const val TAG = "DoseKeeper/Widget"
        private const val PREFS = "dosekeeper_widget"
        private const val KEY_AS_OF = "as_of"
        private const val KEY_ZONE = "zone"
        private const val KEY_DOSES = "doses"

        /** The daily safety net syncs at least every 42 h or so. No sync for longer: something's wrong. */
        private const val MAX_AGE_MS = 48 * 60 * 60 * 1000L

        /**
         * Android hands an app one broadcast at a time, so a redraw at the same moment as a dose
         * alarm could hold up the ring. A few seconds later it can't.
         */
        private const val AFTER_RING_MS = 5_000L

        private val NOT_UP_TO_DATE = Shown("DoseKeeper", "Not up to date", "Tap to open the app", 0L)

        /** The doses from the last sync, as of [asOf]. Null when it couldn't read them. */
        fun update(context: Context, asOf: Long, doses: List<*>?) {
            runCatching {
                val edit = prefs(context).edit().clear()
                if (doses != null) {
                    edit.putLong(KEY_AS_OF, asOf)
                        .putString(KEY_ZONE, TimeZone.getDefault().id)
                        .putString(KEY_DOSES, JSONArray(doses).toString())
                }
                // Not saved (disk full): no doses beat old ones coming back with the next process.
                if (!edit.commit()) context.deleteSharedPreferences(PREFS)
            }.onFailure { Log.e(TAG, "couldn't save the doses", it) }
            refresh(context)
        }

        /** Draws the widget again, if there is one. Never throws: the alarm screen calls it too. */
        fun refresh(context: Context, now: Long = System.currentTimeMillis()) {
            runCatching {
                if (!DeviceStorage.isUnlocked(context)) return
                val widgets = AppWidgetManager.getInstance(context) ?: return
                val ids = widgets.getAppWidgetIds(ComponentName(context, NextDoseWidget::class.java))
                if (ids.isEmpty()) return
                val shown = runCatching { describe(context, now) }
                    .onFailure { Log.e(TAG, "couldn't read the doses", it) }
                    .getOrNull() ?: NOT_UP_TO_DATE
                val views = RemoteViews(context.packageName, R.layout.next_dose_widget)
                views.setTextViewText(R.id.widget_label, shown.label)
                views.setTextViewText(R.id.widget_headline, shown.headline)
                views.setTextViewText(R.id.widget_detail, shown.detail)
                views.setContentDescription(
                    R.id.widget_root,
                    listOf("DoseKeeper", shown.label, shown.headline, shown.detail)
                        .distinct().filter { it.isNotEmpty() }.joinToString(". "),
                )
                views.setOnClickPendingIntent(R.id.widget_root, openToday(context))
                widgets.updateAppWidget(ids, views)
                if (shown.until > 0) redrawAt(context, shown.until + AFTER_RING_MS)
            }.onFailure { Log.e(TAG, "couldn't draw the widget", it) }
        }

        /** Null when the doses are missing or can't be trusted: too old, or from another time zone. */
        private fun describe(context: Context, now: Long): Shown? {
            val prefs = prefs(context)
            val doses = JSONArray(prefs.getString(KEY_DOSES, null) ?: return null)
            val asOf = prefs.getLong(KEY_AS_OF, 0L)
            if (prefs.getString(KEY_ZONE, null) != TimeZone.getDefault().id) return null
            // Before that day: the clock went back, and the doses start only then.
            if (now < midnight(asOf) || now > asOf + MAX_AGE_MS) return null

            val today = midnight(now)
            val tomorrow = midnight(now, daysLater = 1)
            var plannedToday = false
            val open = mutableListOf<AlarmService.Due>() // not answered, in order of time
            for (i in 0 until doses.length()) {
                val dose = doses.getJSONObject(i)
                val id = dose.getLong("id")
                val at = dose.getLong("at")
                if (at in today until tomorrow) plannedToday = true
                if (dose.getBoolean("done") || at <= now && isAnswered(context, id)) continue
                val snoozedUntil = if (at <= now) AlarmScheduler.snoozedUntil(context, id) else 0L
                open += AlarmService.Due(id, dose.getString("name"), dose.getString("dosage"), at, snoozedUntil)
            }

            // The same 2 h as everywhere: later than that, an unanswered dose is missed.
            val (current, missed) = open.filter { it.triggerAt <= now }.partition {
                now <= it.triggerAt + AlarmScheduler.LATE_RING_WINDOW_MS || now < it.snoozedUntil
            }
            val due = current.filter { it.snoozedUntil <= now }
            val ahead = open.filter { it.triggerAt > now }
            val next = ahead.filter { it.triggerAt == ahead.first().triggerAt }

            val changes = open.flatMap {
                listOf(it.triggerAt, it.triggerAt + AlarmScheduler.LATE_RING_WINDOW_MS + 1, it.snoozedUntil)
            } + listOf(tomorrow, asOf + MAX_AGE_MS + 1)
            val until = changes.filter { it > now }.min()

            // The date, not "tomorrow": Android can stop the app from ever drawing this again
            // (a force-stop), and an old "All done today" must not pass for today's.
            val date = format("EEE d MMM", now)
            return when {
                due.isNotEmpty() -> Shown(
                    date,
                    if (due.size == 1) "Due now" else "${due.size} doses due",
                    due.groupBy { it.triggerAt }.entries.joinToString { (at, doses) ->
                        "${format("HH:mm", at)} ${doses.joinToString { it.label }}"
                    },
                    until,
                )
                current.isNotEmpty() -> Shown(
                    date,
                    "Snoozed until ${format("HH:mm", current.minOf { it.snoozedUntil })}",
                    current.joinToString { it.label },
                    until,
                )
                next.isNotEmpty() && next.first().triggerAt < tomorrow -> Shown(
                    "${if (next.size == 1) "Next dose" else "Next ${next.size} doses"}, $date",
                    format("HH:mm", next.first().triggerAt),
                    next.joinToString { it.label },
                    until,
                )
                else -> Shown(
                    date,
                    when (val count = missed.count { it.triggerAt >= today }) {
                        0 -> when {
                            plannedToday -> "All done today"
                            next.isNotEmpty() -> "Nothing planned today"
                            else -> "Nothing planned"
                        }
                        else -> "$count missed today"
                    },
                    if (next.isEmpty()) "" else {
                        "Next: ${format("EEE d MMM, HH:mm", next.first().triggerAt)} ${next.joinToString { it.label }}"
                    },
                    until,
                )
            }
        }

        /** Taken or skipped natively, and waiting for the next sync to reach the database. */
        private fun isAnswered(context: Context, doseId: Long): Boolean =
            when (DeviceStorage.latestAction(context, doseId).getString("pending_action_$doseId", null)) {
                OutstandingNotifier.ACTION_TAKEN, OutstandingNotifier.ACTION_SKIPPED -> true
                else -> false
            }

        /** Not a wakeup: it waits until the phone is awake, and nobody looks at it before that. */
        private fun redrawAt(context: Context, at: Long) {
            val alarms = context.getSystemService(AlarmManager::class.java)
            val redraw = PendingIntent.getBroadcast(
                context,
                0,
                Intent(context, NextDoseWidget::class.java),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            if (AlarmScheduler.canScheduleExact(context)) {
                alarms.setExact(AlarmManager.RTC, at, redraw)
            } else {
                alarms.set(AlarmManager.RTC, at, redraw)
            }
        }

        /**
         * CLEAR_TOP: back to the app that is open, however it was started. Without it, a file
         * picker still open on top got a second copy of the app over it.
         */
        private fun openToday(context: Context): PendingIntent = PendingIntent.getActivity(
            context,
            0,
            Intent(context, MainActivity::class.java)
                .setAction(Intent.ACTION_MAIN) // as the launcher icon does, for the same reason
                .addCategory(Intent.CATEGORY_LAUNCHER)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
                .putExtra(MainActivity.EXTRA_OPEN_TODAY, true),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        private fun midnight(at: Long, daysLater: Int = 0): Long = Calendar.getInstance().apply {
            timeInMillis = at
            for (field in listOf(Calendar.HOUR_OF_DAY, Calendar.MINUTE, Calendar.SECOND, Calendar.MILLISECOND)) {
                set(field, 0)
            }
            add(Calendar.DAY_OF_MONTH, daysLater)
        }.timeInMillis

        /** English and 24-hour, like the rest of the app. */
        private fun format(pattern: String, at: Long): String =
            SimpleDateFormat(pattern, Locale.ENGLISH).format(Date(at))

        private fun prefs(context: Context) = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
    }
}
