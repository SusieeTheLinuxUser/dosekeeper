package dev.susiee.dosekeeper

import android.app.AlarmManager
import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.media.MediaPlayer
import android.os.Looper
import android.widget.Button
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.android.controller.ServiceController
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowMediaPlayer
import java.time.Duration

/**
 * Android can deliver an alarm many seconds late, just after a restart say, and an alarm it has
 * already sent can't be cancelled any more. The dose must ring once, and not at all when it was
 * answered meanwhile. In doubt it rings.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class LateAlarmTest {
    private lateinit var context: Context
    private lateinit var service: ServiceController<AlarmService>
    private val now = System.currentTimeMillis()
    private val players = mutableListOf<MediaPlayer>() // one for every time the sound starts

    @Before fun setUp() {
        context = RuntimeEnvironment.getApplication()
        DeviceStorage.migrated.clear() // process-wide; a fresh install-update each test
        ShadowMediaPlayer.setMediaInfoProvider { ShadowMediaPlayer.MediaInfo(5_000, 0) }
        ShadowMediaPlayer.setCreateListener { player, _ -> players += player }
        service = Robolectric.buildService(AlarmService::class.java).create()
    }

    @After fun tearDown() {
        service.destroy() // the list of ringing doses is process-wide too
    }

    // --- one ring ---

    @Test fun aDoseSetAgainWhileItsAlarmIsOnItsWayRingsOnce() {
        RingingDoseStore(context).add(AlarmService.Due(7, "Med", "", now - 60_000)) // it rang, then the phone restarted
        AlarmScheduler.rearmAll(context, now - 20_000) // before the unlock: for 10 s later
        val first = sent(7)
        AlarmScheduler.rearmAll(context, now - 5_000) // after it: Android still hasn't delivered the first
        assertEquals(now + 5_000, alarm(7).triggerAtTime) // set again
        val second = sent(7)

        deliver(first)
        deliver(second)

        assertTrue(players.single().isPlaying) // the sound never started over
        assertEquals(listOf(7L), onScreen())
    }

    @Test fun aSoundThatBrokeStartsAgain() {
        val alarm = goesOff(7, 5_000)
        deliver(alarm)
        players.last().stop()
        deliver(alarm)
        assertTrue(players[1].isPlaying)

        players.last().release()
        deliver(alarm)
        assertTrue(players[2].isPlaying)
    }

    @Test fun aSecondDoseAtTheSameMinuteStillRings() {
        val first = goesOff(7, 5_000)
        val second = goesOff(8, 5_000)
        deliver(first)
        deliver(second)
        assertEquals(2, players.size) // the sound starts again for it
        assertEquals(listOf(7L, 8L), onScreen())

        deliver(first) // both come twice
        deliver(second)
        assertEquals(2, players.size)
        assertTrue(players.last().isPlaying)
        assertEquals(setOf(7L, 8L), onScreen().toSet())
    }

    // --- no ring after an answer ---

    @Test fun aDoseTakenOnTodayStaysSilentWhenItsLateAlarmArrives() {
        val late = mapOf(7L to goesOff(7, 5_000), 8L to goesOff(8, 5_000, snoozedUntil = now - 5_000))
        late.forEach { (id, alarm) ->
            channel("cancelDose", "doseId" to id)

            deliver(alarm)

            assertFalse(AlarmService.isRinging(id))
            assertEquals(0, players.size)
            assertFalse(FiredAlarmEvents.hasFired(context, id)) // and nothing says that it rang
        }
    }

    @Test fun aTapJustBeforeTheSoundStartsStopsIt() {
        deliver(goesOff(8, 5_000))
        AlarmReceiver().onReceive(context, goesOff(7, 5_000)) // the service starts a moment later
        channel("cancelDose", "doseId" to 7L)

        runService()

        assertFalse(AlarmService.isRinging(7))
        assertEquals(listOf(8L), onScreen()) // the other dose goes on
        assertTrue(players.last().isPlaying)
    }

    @Test fun aSnoozeAnsweredJustBeforeItRingsEndsQuietly() {
        AlarmReceiver().onReceive(context, goesOff(7, 5_000, snoozedUntil = now - 5_000))
        channel("cancelDose", "doseId" to 7L) // the service starts a moment later

        service.get().onStartCommand(shadowOf(RuntimeEnvironment.getApplication()).nextStartedService, 0, 1)

        val ended = shadowOf(service.get())
        assertTrue(ended.isStoppedBySelf)
        assertEquals(0, players.size)
        assertNotNull("Android crashes an app that ends this service without showing it", ended.lastForegroundNotification)
        assertNull(ended.lastForegroundNotification.fullScreenIntent) // no alarm screen
        assertEquals(Notification.GROUP_ALERT_SUMMARY, ended.lastForegroundNotification.groupAlertBehavior) // and no pop-up
        assertNotEquals(AlarmService.NOTIFICATION_ID, ended.lastForegroundNotificationId)
    }

    @Test fun aDoseRightBehindAnAnsweredSnoozeRings() {
        AlarmReceiver().onReceive(context, goesOff(7, 5_000, snoozedUntil = now - 5_000))
        channel("cancelDose", "doseId" to 7L)
        runService()

        deliver(goesOff(8, 5_000))

        assertEquals(listOf(8L), onScreen())
        assertTrue(players.single().isPlaying)
    }

    @Test fun anAnswerStopsTheSecondAlarmToo() {
        val ways = listOf<(Long) -> Unit>(
            { tap(it, R.id.alarm_taken) },
            {
                val taken = Intent(context, OutstandingActionReceiver::class.java)
                    .putExtra(AlarmScheduler.EXTRA_DOSE_ID, it)
                    .putExtra(OutstandingNotifier.EXTRA_ACTION, OutstandingNotifier.ACTION_TAKEN)
                OutstandingActionReceiver().onReceive(context, taken)
                runService()
            },
        )
        ways.forEachIndexed { i, answer ->
            val id = 7L + i
            deliver(goesOff(id, 15_000))
            assertTrue(AlarmService.isRinging(id))
            val second = goesOff(id, 5_000)
            answer(id)

            deliver(second)

            assertFalse(AlarmService.isRinging(id))
            assertEquals(i + 1, players.size)
        }
    }

    @Test fun aSnoozeOutlastsTheSecondAlarmAndRingsAtItsEnd() {
        deliver(goesOff(7, 15_000))
        val second = goesOff(7, 5_000)
        tap(7, R.id.alarm_snooze)
        val snooze = sent(7)

        deliver(second)

        assertFalse(AlarmService.isRinging(7))
        // The snooze's own alarm and its entry for a restart are still there.
        assertEquals(snooze.getLongExtra(AlarmScheduler.EXTRA_SNOOZED_UNTIL, 0), alarm(7).triggerAtTime)
        val entry = DeviceStorage.prefs(context, "dosekeeper_armed_alarms").getString("7", null)
        assertEquals(alarm(7).triggerAtTime, JSONObject(entry!!).getLong("snoozedUntil"))

        val answeredAt = DeviceStorage.prefs(context, BootReceiver.PREFS).getLong("pending_action_at_7", 0)
        channel("ackPendingAction", "doseId" to 7L, "at" to answeredAt) // the sync has seen the snooze
        deliver(snooze)
        assertTrue(AlarmService.isRinging(7))
        assertTrue(players.last().isPlaying)
    }

    @Test fun aSnoozeMovesAnAlarmThatWouldComeSooner() {
        deliver(goesOff(7, 15_000))
        goesOff(7, -60_000) // set again meanwhile, for a minute from now
        tap(7, R.id.alarm_snooze)

        assertTrue(alarm(7).triggerAtTime >= now + 5 * 60_000) // the shortest snooze
    }

    @Test fun aSnoozeTakesTheSpareAway() {
        val first = goesOff(7, -5_500) // in 5.5 seconds
        AlarmScheduler.rearmAll(context) // a restart message in its last seconds sets a spare
        deliver(first)
        tap(7, R.id.alarm_snooze)

        assertTrue(alarm(7).triggerAtTime >= now + 5 * 60_000) // the snooze is the only one left
    }

    // --- in doubt it rings ---

    @Test fun aDoseThatIsDueAgainAfterAnAnswerRings() {
        val late = goesOff(7, 5_000)
        channel("cancelDose", "doseId" to 7L) // Taken, or a pause
        // The clock was an hour ahead until now, so this answer looks newer than any new alarm.
        answers().edit().putLong("7", now + 3_600_000).commit()
        channel(
            "scheduleDose", "doseId" to 7L, "triggerAt" to now + 10_000, "ringStart" to now - 60_000,
            "ringAgain" to true, "medName" to "Med", "dosage" to "",
        ) // Undo, or a resume

        deliver(late)
        assertFalse(AlarmService.isRinging(7))
        deliver(sent(7))
        assertTrue(AlarmService.isRinging(7))
    }

    @Test fun aDroppedAlarmAsksForASync() {
        // Taken, taken back, and the app was closed before its own sync: only this one sets the dose again.
        val late = goesOff(7, 5_000)
        channel("cancelDose", "doseId" to 7L)
        val (running, again) = listOf("running", "again")
            .map { BackgroundSync::class.java.getDeclaredField(it).apply { isAccessible = true } }
        running.setBoolean(BackgroundSync, true) // so that it is only noted
        try {
            deliver(late)
            assertFalse(AlarmService.isRinging(7)) // a ring would ask for one too
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(3))
            assertTrue(again.getBoolean(BackgroundSync))
        } finally {
            listOf(running, again).forEach { it.setBoolean(BackgroundSync, false) }
        }
    }

    @Test fun anAnswerFromBeforeTheAlarmNeverSilencesIt() {
        // Clearing the old answer failed (disk full), and it is back after the app was closed.
        val alarm = goesOff(7, 5_000)
        answers().edit().putLong("7", now - 60_000).commit()

        deliver(alarm)

        assertTrue(AlarmService.isRinging(7))
    }

    @Test fun anAlarmFromAnOlderVersionOfTheAppRings() {
        channel("cancelDose", "doseId" to 7L)
        val old = Intent(context, AlarmReceiver::class.java) // it doesn't say what it was armed for
            .putExtra(AlarmScheduler.EXTRA_DOSE_ID, 7L)
            .putExtra(AlarmScheduler.EXTRA_TRIGGER_AT, now - 5_000)

        deliver(old)

        assertTrue(AlarmService.isRinging(7))
    }

    // --- Android ---

    /** Arms [doseId]'s alarm so that it went off [ago] ms ago. What Android then sends is out of the app's reach. */
    private fun goesOff(doseId: Long, ago: Long, snoozedUntil: Long = 0L): Intent {
        assertTrue(AlarmScheduler.schedule(context, doseId, now - ago, "Med", "", now - 60_000, snoozedUntil))
        return sent(doseId)
    }

    private fun alarm(doseId: Long) =
        shadowOf(context.getSystemService(AlarmManager::class.java)).scheduledAlarms
            .single { shadowOf(it.operation).savedIntent.getLongExtra(AlarmScheduler.EXTRA_DOSE_ID, -1) == doseId }

    /** A copy: Android sends the alarm as it is now, whatever the app does to it afterwards. */
    private fun sent(doseId: Long) = Intent(shadowOf(alarm(doseId).operation).savedIntent)

    private fun deliver(alarm: Intent) {
        AlarmReceiver().onReceive(context, alarm)
        runService()
    }

    /** Hands the service what the app has sent it, and closes it when it asks for that. */
    private fun runService() {
        val app = shadowOf(RuntimeEnvironment.getApplication())
        generateSequence { app.nextStartedService }.forEach {
            service.get().onStartCommand(it, 0, 1)
            if (shadowOf(service.get()).isStoppedBySelf) {
                service.destroy()
                service = Robolectric.buildService(AlarmService::class.java).create()
            }
        }
    }

    /** The doses that the alarm screen lists. */
    private fun onScreen(): List<Long> {
        val shown = shadowOf(context.getSystemService(NotificationManager::class.java))
            .getNotification(AlarmService.NOTIFICATION_ID)
        return AlarmService.dosesFrom(shadowOf(shown.fullScreenIntent).savedIntent.extras).map { it.id }
    }

    private fun tap(doseId: Long, button: Int) {
        // Robolectric calls a missing callback when the screen isn't locked.
        shadowOf(context.getSystemService(KeyguardManager::class.java)).setKeyguardLocked(true)
        val due = AlarmService.Due(doseId, "Med", "", now - 60_000)
        val intent = Intent(context, AlarmActivity::class.java).putExtras(AlarmService.dosesBundle(listOf(due)))
        Robolectric.buildActivity(AlarmActivity::class.java, intent).setup().get()
            .findViewById<Button>(button).performClick()
        runService()
    }

    private fun answers() = DeviceStorage.prefs(context, "dosekeeper_answered_doses")

    private fun channel(method: String, vararg args: Pair<String, Any>) =
        AlarmChannel.handle(context, MethodCall(method, mapOf(*args)), object : MethodChannel.Result {
            override fun success(result: Any?) = assertEquals(true, result)
            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) = error(errorCode)
            override fun notImplemented() = error("$method missing")
        })
}
