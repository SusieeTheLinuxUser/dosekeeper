package dev.susiee.dosekeeper

import android.app.AlarmManager
import android.app.Application
import android.app.KeyguardManager
import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.content.ContextWrapper
import android.content.Intent
import android.content.SharedPreferences
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.os.UserManager
import android.view.View
import android.widget.Button
import android.widget.TextView
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowAlarmManager
import org.xmlpull.v1.XmlPullParser
import java.util.Calendar
import java.util.GregorianCalendar
import java.util.SimpleTimeZone
import java.util.TimeZone

/** What the home-screen widget says, read from the drawn view. The fixed dates are around Wed 23 Dec 2026. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class NextDoseWidgetTest {
    private val phoneZone = TimeZone.getDefault()
    private lateinit var context: Application
    private var widgetId = 0

    @Before fun setUp() {
        TimeZone.setDefault(TimeZone.getTimeZone("Europe/Warsaw"))
        context = RuntimeEnvironment.getApplication()
        DeviceStorage.migrated.clear()
        ShadowAlarmManager.setCanScheduleExactAlarms(true) // as on a phone; Robolectric says no
        widgetId = placeWidget()
    }

    @After fun tearDown() = TimeZone.setDefault(phoneZone)

    private val widgets get() = shadowOf(AppWidgetManager.getInstance(context))
    private val redraws get() =
        shadowOf(context.getSystemService(AlarmManager::class.java)).scheduledAlarms
            .filter { shadowOf(it.operation).savedIntent.component?.className == NextDoseWidget::class.java.name }

    private fun placeWidget(): Int {
        val id = widgets.createWidget(NextDoseWidget::class.java, R.layout.next_dose_widget)
        widgets.bindAppWidgetId(id, ComponentName(context, NextDoseWidget::class.java))
        return id
    }

    private fun at(day: Int, hour: Int, minute: Int = 0) =
        GregorianCalendar(2026, Calendar.DECEMBER, day, hour, minute).timeInMillis

    private fun dose(id: Long, at: Long, name: String = "Alphazine", dosage: String = "", done: Boolean = false) =
        mapOf("id" to id, "at" to at, "name" to name, "dosage" to dosage, "done" to done)

    /** What Dart sends after a sync or an answer. No list at all: it couldn't read the doses. */
    private fun sync(asOf: Long, vararg doses: Map<String, Any>) = send(asOf, doses.toList())

    private fun send(asOf: Long, doses: List<Map<String, Any>>?) {
        val result = object : MethodChannel.Result {
            override fun success(result: Any?) = assertEquals(true, result)
            override fun error(code: String, message: String?, details: Any?) = throw AssertionError(message)
            override fun notImplemented() = throw AssertionError("not implemented")
        }
        assertTrue(AlarmChannel.handle(context, MethodCall("updateWidget", mapOf("asOf" to asOf, "doses" to doses)), result))
    }

    /** Label, headline and detail as they are now, without drawing again. */
    private fun shown(id: Int = widgetId): List<String> = widgets.getViewFor(id).let { view ->
        listOf(R.id.widget_label, R.id.widget_headline, R.id.widget_detail)
            .map { view.findViewById<TextView>(it).text.toString() }
    }

    private fun shownAt(now: Long): List<String> {
        NextDoseWidget.refresh(context, now)
        return shown()
    }

    /** A time zone where it is noon now: for code that reads the real clock, far from midnight. */
    private fun makeItNoon(): Long {
        val now = System.currentTimeMillis()
        val day = 24 * 60 * 60 * 1000L
        TimeZone.setDefault(SimpleTimeZone((day / 2 - now % day).toInt(), "noon"))
        return now
    }

    /** From Android, which only sends the widget what its manifest entry asks for. */
    private fun broadcast(action: String) {
        val receivers = context.packageManager.queryBroadcastReceivers(Intent(action), 0).map { it.activityInfo.name }
        assertTrue("$action is not in the manifest", NextDoseWidget::class.java.name in receivers)
        NextDoseWidget().onReceive(context, Intent(action).setClass(context, NextDoseWidget::class.java))
    }

    private fun alarmScreen(vararg doses: AlarmService.Due): AlarmActivity {
        shadowOf(context.getSystemService(KeyguardManager::class.java)).setKeyguardLocked(true)
        val intent = Intent(context, AlarmActivity::class.java).putExtras(AlarmService.dosesBundle(doses.toList()))
        return Robolectric.buildActivity(AlarmActivity::class.java, intent).setup().get()
    }

    private val notUpToDate = listOf("DoseKeeper", "Not up to date", "Tap to open the app")

    @Test fun goesThroughTheDay() {
        sync(
            at(23, 7),
            dose(1, at(23, 8), dosage = "1 pill"),
            dose(2, at(23, 20), "Betamol"),
            dose(3, at(24, 8), dosage = "1 pill"),
        )
        assertEquals(listOf("Next dose, Wed 23 Dec", "08:00", "Alphazine - 1 pill"), shownAt(at(23, 7)))
        assertEquals(listOf("Wed 23 Dec", "Due now", "08:00 Alphazine - 1 pill"), shownAt(at(23, 8)))
        // The 2 h grace ends: missed, which the notification tells. Here the next one counts.
        assertEquals(listOf("Wed 23 Dec", "Due now", "08:00 Alphazine - 1 pill"), shownAt(at(23, 10)))
        assertEquals(listOf("Next dose, Wed 23 Dec", "20:00", "Betamol"), shownAt(at(23, 10) + 1))
        // Nothing left today, but not "all done": two were never answered.
        assertEquals(
            listOf("Wed 23 Dec", "2 missed today", "Next: Thu 24 Dec, 08:00 Alphazine - 1 pill"),
            shownAt(at(23, 23)),
        )
        // Midnight.
        assertEquals(listOf("Next dose, Thu 24 Dec", "08:00", "Alphazine - 1 pill"), shownAt(at(24, 0)))
    }

    @Test fun saysWhenTodayIsDoneOrEmpty() {
        val done = dose(1, at(23, 8), done = true)
        sync(at(23, 9), done, dose(2, at(25, 8), "Betamol"))
        assertEquals(listOf("Wed 23 Dec", "All done today", "Next: Fri 25 Dec, 08:00 Betamol"), shownAt(at(23, 9)))
        assertEquals(listOf("Thu 24 Dec", "Nothing planned today", "Next: Fri 25 Dec, 08:00 Betamol"), shownAt(at(24, 0)))

        // An evening dose taken early counts too.
        sync(at(23, 9), done, dose(3, at(23, 20), done = true))
        assertEquals(listOf("Wed 23 Dec", "All done today", ""), shownAt(at(23, 9)))

        // The last medicine paused, deleted or made as-needed.
        sync(at(23, 9))
        assertEquals(listOf("Wed 23 Dec", "Nothing planned today", ""), shownAt(at(23, 9)))
    }

    @Test fun listsEveryDoseOfTheMoment() {
        sync(
            at(23, 7),
            dose(1, at(23, 8), dosage = "1 pill"),
            dose(2, at(23, 8), "Betamol"),
            dose(3, at(23, 9), "Gammacet"),
        )
        assertEquals(listOf("Next 2 doses, Wed 23 Dec", "08:00", "Alphazine - 1 pill, Betamol"), shownAt(at(23, 7)))
        assertEquals(
            listOf("Wed 23 Dec", "3 doses due", "08:00 Alphazine - 1 pill, Betamol, 09:00 Gammacet"),
            shownAt(at(23, 9)),
        )
    }

    @Test fun aDoseFromJustBeforeMidnightIsStillDueAfterIt() {
        sync(at(23, 23), dose(1, at(23, 23, 30)), dose(2, at(24, 8), "Betamol"))
        assertEquals(listOf("Thu 24 Dec", "Due now", "23:30 Alphazine"), shownAt(at(24, 0, 30)))
        assertEquals(listOf("Next dose, Thu 24 Dec", "08:00", "Betamol"), shownAt(at(24, 1, 31)))
        // Missed by then, but that was yesterday: today is done all the same.
        sync(at(24, 9), dose(1, at(23, 23, 30)), dose(2, at(24, 8), "Betamol", done = true))
        assertEquals(listOf("Thu 24 Dec", "All done today", ""), shownAt(at(24, 9)))
    }

    @Test fun followsTakenAndSnoozeOnTheAlarmScreenBeforeTheNextSync() {
        val now = makeItNoon()
        val dueAt = now - 60_000
        sync(now, dose(1, dueAt), dose(2, dueAt, "Betamol"))
        assertEquals("2 doses due", shown()[1])

        alarmScreen(AlarmService.Due(1, "Alphazine", "", dueAt)).findViewById<Button>(R.id.alarm_taken).performClick()
        assertEquals(listOf("Due now", "11:59 Betamol"), shown().drop(1))

        alarmScreen(AlarmService.Due(2, "Betamol", "", dueAt)).findViewById<Button>(R.id.alarm_snooze).performClick()
        assertEquals(listOf("Snoozed until 12:10", "Betamol"), shown().drop(1))
        // A sync that read the database just before those two answers can't undo them here.
        sync(now, dose(1, dueAt), dose(2, dueAt, "Betamol"))
        assertEquals(listOf("Snoozed until 12:10", "Betamol"), shown().drop(1))
    }

    @Test fun aSnoozePastTheGraceIsNotCalledMissed() {
        sync(at(23, 9, 55), dose(1, at(23, 8)), dose(2, at(23, 20), "Betamol"))
        AlarmScheduler.schedule(
            context, 1, at(23, 10, 25), "Alphazine", "", ringStart = at(23, 8), snoozedUntil = at(23, 10, 25),
        )
        assertEquals(listOf("Wed 23 Dec", "Snoozed until 10:25", "Alphazine"), shownAt(at(23, 10, 10)))
        assertEquals(at(23, 10, 25) + 5_000, redraws.single().triggerAtTime)
        // Another dose comes due meanwhile: that one can be taken now.
        sync(at(23, 9, 55), dose(1, at(23, 8)), dose(2, at(23, 10, 5), "Betamol"))
        assertEquals(listOf("Wed 23 Dec", "Due now", "10:05 Betamol"), shownAt(at(23, 10, 10)))
    }

    @Test fun aSnoozeThatRingsPastTheGraceIsDue() {
        val now = makeItNoon()
        val hour = 60 * 60 * 1000L
        val (dueAt, ringsAt) = now - 3 * hour to now + 60_000
        AlarmScheduler.schedule(context, 1, ringsAt, "Alphazine", "", ringStart = dueAt, snoozedUntil = ringsAt)
        val alarm = shadowOf(context.getSystemService(AlarmManager::class.java)).scheduledAlarms.single()
        sync(now, dose(1, dueAt), dose(2, dueAt, "Betamol"))
        assertEquals(listOf("Snoozed until 12:01", "Alphazine"), shown().drop(1))

        AlarmReceiver.recordFired(context, shadowOf(alarm.operation).savedIntent)
        assertEquals(listOf("Due now", "09:00 Alphazine"), shownAt(ringsAt).drop(1))
        assertEquals(ringsAt + 2 * hour + 1 + 5_000, redraws.single().triggerAtTime)
        assertEquals("Due now", shownAt(ringsAt + 2 * hour)[1])
        assertEquals("2 missed today", shownAt(ringsAt + 2 * hour + 1)[1])
    }

    @Test fun followsTakenAndSkipOnTheMissedDoseNotification() {
        for ((id, action) in listOf(1L to OutstandingNotifier.ACTION_TAKEN, 2L to OutstandingNotifier.ACTION_SKIPPED)) {
            val now = makeItNoon()
            val missedAt = now - 3 * 60 * 60 * 1000L
            sync(now, dose(id, missedAt))
            assertEquals("1 missed today", shown()[1])

            OutstandingActionReceiver().onReceive(
                context,
                Intent(context, OutstandingActionReceiver::class.java)
                    .putExtra(AlarmScheduler.EXTRA_DOSE_ID, id)
                    .putExtra(OutstandingNotifier.EXTRA_ACTION, action),
            )
            assertEquals("All done today", shown()[1])
        }
    }

    @Test fun redrawsItselfWhenTimeChangesWhatItSays() {
        val doses = arrayOf(dose(1, at(23, 8)), dose(2, at(24, 8)))
        fun redrawAfter(now: Long): Long {
            shownAt(now)
            // Always the one alarm, and never a wakeup or one that Android treats like a dose's.
            val alarms = shadowOf(context.getSystemService(AlarmManager::class.java)).scheduledAlarms
            assertEquals(1, alarms.size)
            assertEquals(AlarmManager.RTC, redraws.single().type)
            assertEquals(0L, redraws.single().windowLengthMs) // exact
            assertNull(redraws.single().alarmClockInfo)
            return redraws.single().triggerAtTime - 5_000 // just after a dose alarm due that moment
        }
        sync(at(23, 7), *doses)
        assertEquals(at(23, 8), redrawAfter(at(23, 7))) // due
        assertEquals(at(23, 10) + 1, redrawAfter(at(23, 8))) // missed
        assertEquals(at(24, 0), redrawAfter(at(23, 11))) // midnight
        assertEquals(at(25, 7) + 1, redrawAfter(at(25, 0))) // too old to trust
        assertEquals(notUpToDate, shownAt(at(25, 7) + 1))
    }

    @Test fun theDayTheClockGoesBackHas25Hours() {
        fun oct25(hour: Int, minute: Int = 0) = GregorianCalendar(2026, Calendar.OCTOBER, 25, hour, minute).timeInMillis
        sync(oct25(9), dose(1, oct25(23, 30)))
        assertEquals(listOf("Next dose, Sun 25 Oct", "23:30", "Alphazine"), shownAt(oct25(9)))
    }

    /** Android 12 with "Alarms & reminders" off: this redraw and a snooze's own alarm can both be late. */
    @Test fun worksWithoutExactAlarms() {
        ShadowAlarmManager.setCanScheduleExactAlarms(false)
        sync(at(23, 8, 6), dose(1, at(23, 8)), dose(2, at(23, 8, 5), "Betamol"))
        AlarmScheduler.schedule(context, 1, at(23, 8, 11), "", "", ringStart = at(23, 8), snoozedUntil = at(23, 8, 11))
        AlarmScheduler.schedule(context, 2, at(23, 8, 16), "", "", ringStart = at(23, 8, 5), snoozedUntil = at(23, 8, 16))
        assertEquals("Snoozed until 08:11", shownAt(at(23, 8, 7))[1])
        assertEquals(at(23, 8, 11) + 5_000, redraws.single().triggerAtTime)
        assertTrue(redraws.single().windowLengthMs != 0L) // Android refuses an exact one
        assertEquals(listOf("Due now", "08:00 Alphazine"), shownAt(at(23, 8, 12)).drop(1))
    }

    @Test fun aNewTimeZoneNeedsANewSync() {
        val now = makeItNoon()
        sync(now, dose(1, now + 60 * 60 * 1000L))
        assertEquals("13:00", shown()[1])
        TimeZone.setDefault(TimeZone.getTimeZone("Asia/Tokyo"))
        broadcast(Intent.ACTION_TIMEZONE_CHANGED)
        assertEquals(notUpToDate, shown())

        // 08:00 on the new clock.
        sync(at(23, 7), dose(4, at(23, 8)))
        assertEquals(listOf("Next dose, Wed 23 Dec", "08:00", "Alphazine"), shownAt(at(23, 7)))
    }

    @Test fun aClockSetBackBeforeTheListsDayNeedsANewSync() {
        sync(at(23, 7), dose(1, at(23, 8)))
        assertEquals(notUpToDate, shownAt(at(22, 23, 59)))
        assertEquals("08:00", shownAt(at(23, 0))[1])
        broadcast(Intent.ACTION_TIME_CHANGED) // so it hears of a new clock at all
    }

    @Test fun saysSoWhenItHasNoUsableDoses() {
        broadcast(AppWidgetManager.ACTION_APPWIDGET_UPDATE)
        assertEquals(notUpToDate, shown()) // no sync yet

        val now = System.currentTimeMillis()
        sync(now)
        assertEquals("Nothing planned today", shown()[1])
        send(now, null) // the sync couldn't read them: not the old ones
        assertEquals(notUpToDate, shown())

        sync(now)
        context.getSharedPreferences("dosekeeper_widget", 0).edit().putString("list", "{").commit()
        assertEquals(notUpToDate, shownAt(now))
    }

    @Test fun dosesThatCouldNotBeSavedDoNotLeaveTheOldOnesBehind() {
        val now = System.currentTimeMillis()
        sync(now)
        val real = context.getSharedPreferences("dosekeeper_widget", 0)
        val diskFull = object : ContextWrapper(context) {
            override fun getSharedPreferences(name: String, mode: Int): SharedPreferences =
                if (name != "dosekeeper_widget") super.getSharedPreferences(name, mode)
                else object : SharedPreferences by real {
                    override fun edit() = object : SharedPreferences.Editor by real.edit() {
                        override fun putString(key: String?, value: String?) = this
                        override fun commit() = false
                    }
                }
        }
        NextDoseWidget.update(diskFull, mapOf("asOf" to now, "doses" to listOf(dose(1, now))))
        assertEquals(notUpToDate, shownAt(now))
    }

    @Test fun afterARestartItWaitsForTheFirstUnlock() {
        val now = makeItNoon()
        sync(now, dose(1, now - 60_000))
        assertEquals("Due now", shown()[1])
        val user = shadowOf(context.getSystemService(UserManager::class.java))
        user.setUserUnlocked(false)
        // Taken on the lock screen: the doses can't be read there, and nothing may break.
        alarmScreen(AlarmService.Due(1, "Alphazine", "", now - 60_000))
            .findViewById<Button>(R.id.alarm_taken).performClick()
        assertEquals("Due now", shown()[1])

        user.setUserUnlocked(true)
        broadcast(AppWidgetManager.ACTION_APPWIDGET_UPDATE) // what Android sends then
        assertEquals("All done today", shown()[1])
    }

    @Test fun aWidgetAddedLaterIsRightAtOnce() {
        val now = makeItNoon()
        widgets.bindAppWidgetId(widgetId, ComponentName("another.app", "another.app.Widget"))
        sync(now, dose(1, now - 60_000))
        assertTrue(redraws.isEmpty()) // no widget, nothing to redraw

        val added = listOf(placeWidget(), placeWidget())
        broadcast(AppWidgetManager.ACTION_APPWIDGET_UPDATE) // also what an app update sends
        for (id in added) assertEquals(listOf("Due now", "11:59 Alphazine"), shown(id).drop(1))
    }

    @Test fun isReadOutAsOneButtonThatOpensToday() {
        sync(at(23, 7), dose(1, at(23, 8), dosage = "1 pill"))
        shownAt(at(23, 7))
        val root = widgets.getViewFor(widgetId).findViewById<View>(R.id.widget_root)
        assertEquals("DoseKeeper. Next dose, Wed 23 Dec. 08:00. Alphazine - 1 pill", root.contentDescription)

        assertTrue(root.performClick())
        val opened = shadowOf(context).nextStartedActivity
        assertEquals(MainActivity::class.java.name, opened.component?.className)
        assertTrue(opened.getBooleanExtra(MainActivity.EXTRA_OPEN_TODAY, false))
        // Never a second copy of an app that is already open: neither now, nor from the launcher
        // icon later (the same action and category).
        assertEquals(Intent.FLAG_ACTIVITY_CLEAR_TOP, opened.flags and Intent.FLAG_ACTIVITY_CLEAR_TOP)
        assertEquals(Intent.ACTION_MAIN, opened.action)
        assertEquals(setOf(Intent.CATEGORY_LAUNCHER), opened.categories)
    }

    @Test fun staysOffTheLockScreenBecauseItNamesMedicines() {
        val xml = context.resources.getXml(R.xml.next_dose_widget)
        while (xml.next() != XmlPullParser.START_TAG) Unit
        val category = xml.getAttributeIntValue("http://schemas.android.com/apk/res/android", "widgetCategory", 0)
        assertEquals(1 or 8, category) // home_screen|not_keyguard
    }

    /** Its usual three cells by one, with the phone sideways: 412x51 dp on a Pixel 4. */
    @Test @Config(qualifiers = "night-xxhdpi") @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun canBeReadInOneLowRowAndInTheDark() {
        sync(at(23, 7), dose(1, at(23, 8), dosage = "1 pill"))
        shownAt(at(23, 7))
        val root = widgets.getViewFor(widgetId).findViewById<View>(R.id.widget_root)
        val (width, height) = listOf(412, 51).map { (it * context.resources.displayMetrics.density).toInt() }
        repeat(3) { // the text size follows the layout
            root.measure(
                View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(height, View.MeasureSpec.EXACTLY),
            )
            root.layout(0, 0, width, height)
        }
        val background = (root.background as GradientDrawable).color!!.defaultColor
        for (id in listOf(R.id.widget_label, R.id.widget_headline, R.id.widget_detail)) {
            val text = root.findViewById<TextView>(id)
            assertTrue("'${text.text}' is cut off", text.layout.getLineBaseline(0) <= text.height)
            assertTrue("'${text.text}' is too dark", Color.luminance(text.currentTextColor) > Color.luminance(background) + 0.3f)
        }
    }
}
