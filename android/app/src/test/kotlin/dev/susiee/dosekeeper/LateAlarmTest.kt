package dev.susiee.dosekeeper

import android.app.AlarmManager
import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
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
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.shadows.ShadowAlarmManager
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

    @Test fun anEditedSnoozeKeepsBothAlarmsAndShowsTheNewDose() {
        deliver(goesOff(7, 5_000))
        tap(7, R.id.alarm_snooze)
        val first = alarm(7)
        val second = secondAlarms(context).single { it.doseId == 7L }
        val original = AlarmService.dueFrom(sent(7))
        val at = DeviceStorage.prefs(context, BootReceiver.PREFS).getLong("pending_action_at_7", 0)
        channel("ackPendingAction", "doseId" to 7L, "at" to at)
        assertEquals(listOf(7L), AlarmScheduler.snoozedDoseIds(context))

        channel("refreshSnooze", "doseId" to 7L, "medName" to "Edited", "dosage" to "2")

        assertTrue(first === alarm(7))
        assertTrue(second === secondAlarms(context).single { it.doseId == 7L })
        assertEquals(original.snoozedUntil, first.triggerAtTime)
        val edited = original.copy(name = "Edited", dosage = "2")
        val snooze = sent(7)
        val again = sentAgain(7)
        for (intent in listOf(snooze, again)) {
            assertEquals(edited, AlarmService.dueFrom(intent))
            assertEquals(first.triggerAtTime, intent.getLongExtra("armedAt", 0L))
        }
        val before = players.size
        deliver(snooze)
        deliver(again)
        assertEquals(before + 1, players.size)
        val shown = shadowOf(context.getSystemService(NotificationManager::class.java))
            .getNotification(AlarmService.NOTIFICATION_ID)
        assertEquals("Time for Edited - 2", shown.extras.getCharSequence(Notification.EXTRA_TITLE).toString())
        assertEquals(listOf(edited), AlarmService.dosesFrom(shadowOf(shown.fullScreenIntent).savedIntent.extras))
    }

    @Test fun aRetryAlreadyReadByAnotherSyncCannotReplaceANewSnooze() {
        deliver(goesOff(7, 5_000))
        tap(7, R.id.alarm_snooze)
        val deadline = alarm(7).triggerAtTime
        assertTrue(deadline >= now + 5 * 60_000)
        retryAndCheckSnooze(deadline)
    }

    @Test fun undoAfterInterruptedCancellationRestoresTheMissingSnoozeAlarm() {
        deliver(goesOff(7, 5_000))
        tap(7, R.id.alarm_snooze)
        val deadline = alarm(7).triggerAtTime

        // Taken on Today got through disarm's cancellations, but the app
        // closed before forget() removed the snooze from the restart registry.
        val manager = context.getSystemService(AlarmManager::class.java)
        allAlarms(context).filter { it.doseId == 7L }.forEach {
            val operation = it.operation!!
            manager.cancel(operation)
            operation.cancel()
        }
        assertTrue(allAlarms(context).none { it.doseId == 7L })
        assertEquals(deadline, AlarmScheduler.snoozedUntil(context, 7L))

        retryAndCheckSnooze(deadline)
    }

    private fun retryAndCheckSnooze(deadline: Long) {
        channel(
            "scheduleDose", "doseId" to 7L, "triggerAt" to now + 10_000, "ringStart" to now - 60_000,
            "ringAgain" to true, "medName" to "Med", "dosage" to "",
        )

        assertEquals(listOf(deadline), ringAlarms(context).filter { it.doseId == 7L }.map { it.triggerAtTime })
        assertEquals(deadline, AlarmScheduler.snoozedUntil(context, 7L))
        val snooze = sent(7)
        assertEquals(deadline, snooze.getLongExtra(AlarmScheduler.EXTRA_SNOOZED_UNTIL, 0L))
        val second = sentAgain(7)
        val at = DeviceStorage.prefs(context, BootReceiver.PREFS).getLong("pending_action_at_7", 0)
        channel("ackPendingAction", "doseId" to 7L, "at" to at)
        val before = players.size
        deliver(snooze)
        assertTrue(AlarmService.isRinging(7))
        deliver(second)
        assertEquals(before + 1, players.size)
        assertTrue(players.last().isPlaying)
    }

    @Test fun aSnoozeTakesTheSpareAway() {
        val first = goesOff(7, -5_500) // in 5.5 seconds
        AlarmScheduler.rearmAll(context) // a restart message in its last seconds sets a spare
        deliver(first)
        tap(7, R.id.alarm_snooze)

        assertTrue(alarm(7).triggerAtTime >= now + 5 * 60_000) // the snooze is the only one left
    }

    // --- the second alarm, 3 minutes later ---

    @Test fun aDoseWhoseAlarmAndroidDroppedRingsWithTheSecond() {
        goesOff(7, 180_000) // Android 14+ drops it when the app takes over 10 s to start

        deliver(sentAgain(7))

        assertTrue(players.single().isPlaying)
        assertEquals(listOf(7L), onScreen())
        assertTrue(FiredAlarmEvents.hasFired(context, 7))
    }

    @Test fun theSecondAlarmLeavesARingAlone() {
        deliver(goesOff(7, 180_000))
        deliver(sentAgain(7))

        assertTrue(players.single().isPlaying) // the sound never started over
        assertEquals(listOf(7L), onScreen())
    }

    @Test fun theSecondAlarmTakesOverFromTheNotification() {
        // Android 12 and 13 refuse the service to an alarm that the app took over 10 s to load for.
        fun refused(doseId: Long, snoozedUntil: Long = 0L) =
            AlarmService.notifyInstead(context, AlarmService.dueFrom(goesOff(doseId, 180_000, snoozedUntil)))
        fun rung() = shadowOf(context.getSystemService(NotificationManager::class.java)).getNotification(4244)
            ?.let { shown -> AlarmService.dosesFrom(shown.extras).map { it.id } }
        refused(7)
        refused(8)

        ShadowMediaPlayer.setMediaInfoProvider { null } // the service can't play a sound
        deliver(sentAgain(7))
        assertEquals(listOf(7L, 8L), rung())

        ShadowMediaPlayer.setMediaInfoProvider { ShadowMediaPlayer.MediaInfo(5_000, 0) }
        deliver(sentAgain(7))
        assertNull("two sounds at once", rung())
        assertTrue(players.last().isPlaying)
        assertEquals(setOf(7L, 8L), onScreen().toSet())

        refused(9, snoozedUntil = now - 180_000)
        deliver(sentAgain(9))
        assertNull("two sounds at once", rung())
        assertTrue(AlarmService.isRinging(9))
    }

    @Test fun anAnswerTakesTheSecondAlarmAway() {
        fun notification(action: String) = { id: Long ->
            val tapped = Intent(context, OutstandingActionReceiver::class.java)
                .putExtra(AlarmScheduler.EXTRA_DOSE_ID, id).putExtra(OutstandingNotifier.EXTRA_ACTION, action)
            OutstandingActionReceiver().onReceive(context, tapped)
            runService()
        }
        val ways = listOf<(Long) -> Unit>(
            { tap(it, R.id.alarm_taken) },
            { channel("cancelDose", "doseId" to it); runService() }, // Taken or Skip on Today, a pause, a deleted medicine
            notification(OutstandingNotifier.ACTION_TAKEN),
            notification(OutstandingNotifier.ACTION_SKIPPED),
        )
        ways.forEachIndexed { i, answer ->
            val id = 7L + i
            deliver(goesOff(id, 60_000)) // so the answer comes before the second alarm's time
            val second = sentAgain(id)

            answer(id)

            assertEquals(0, allAlarms(context).size) // or the lock screen would show it
            deliver(second) // it was on its way already
            assertFalse(AlarmService.isRinging(id))
            assertEquals(i + 1, players.size)
        }
    }

    @Test fun anAnsweredDoseLeavesTheSecondAlarmOfTheOther() {
        deliver(goesOff(7, 180_000))
        goesOff(8, 180_000) // dropped
        tap(7, R.id.alarm_taken)

        assertEquals(listOf(8L), secondAlarms(context).map { it.doseId })
        deliver(sentAgain(8))
        assertEquals(listOf(8L), onScreen())
        assertTrue(players.last().isPlaying)
    }

    @Test fun aSnoozeHasItsOwnSecondAlarm() {
        deliver(goesOff(7, 180_000))
        val old = sentAgain(7)
        tap(7, R.id.alarm_snooze)

        deliver(old)
        assertFalse(AlarmService.isRinging(7))
        assertTrue(alarm(7).triggerAtTime >= now + 5 * 60_000) // the shortest snooze, and ringAlarms has seen its second

        assertTrue(AlarmScheduler.schedule(context, 8, now - 180_000, "Med", "", now - 900_000, now - 180_000)) // one that ended
        deliver(sentAgain(8))
        assertTrue(AlarmService.isRinging(8))
        assertTrue(players.last().isPlaying)
    }

    @Test fun aMovedDoseLosesOnlyItsSecondAlarm() {
        goesOff(7, 180_000) // dropped, or the phone was off. A restart sets it again
        AlarmScheduler.rearmAll(context)
        channel("cancelSecondAlarm", "doseId" to 7L) // and the sync sees another time, or another time zone

        assertEquals(emptyList<Long>(), secondAlarms(context).map { it.doseId })
        assertTrue(DeviceStorage.prefs(context, "dosekeeper_armed_alarms").contains("7")) // for one more restart
        deliver(Intent(allAlarms(context).single().intent)) // it can be the only ring this dose gets
        assertTrue(AlarmService.isRinging(7))
        assertTrue(players.single().isPlaying)
    }

    @Test fun aSnoozeOfAMovedDoseKeepsItsSecondAlarm() {
        deliver(goesOff(7, 5_000))
        tap(7, R.id.alarm_snooze)
        channel("cancelSecondAlarm", "doseId" to 7L) // the sync doesn't know yet that it rang

        assertEquals(listOf(7L), secondAlarms(context).map { it.doseId })
    }

    @Test fun aSnoozeKeepsItsSecondAlarmAfterAnotherSyncHasStoredTheRing() {
        deliver(goesOff(7, 5_000))
        tap(7, R.id.alarm_snooze)
        val fired = FiredAlarmEvents.read(context).single().getValue("firedAt") as Long
        assertTrue(FiredAlarmEvents.ack(context, 7L, fired))
        assertFalse(FiredAlarmEvents.hasFired(context, 7L))

        channel("cancelSecondAlarm", "doseId" to 7L) // the older sync saw no fired time
        assertEquals(listOf(7L), secondAlarms(context).map { it.doseId })
    }

    @Test fun onlyTheNextTwoDaysHaveSecondAlarms() {
        // Android allows 500 alarms per app: with one for each dose of the 8 days, 32 doses a day would be too many.
        val day = 24 * 60 * 60_000L
        AlarmScheduler.schedule(context, 7, now + day, "Med", "")
        AlarmScheduler.schedule(context, 8, now + 3 * day, "Med", "")
        assertEquals(listOf(7L), secondAlarms(context).map { it.doseId })

        AlarmScheduler.schedule(context, 7, now + 3 * day, "Med", "") // its time was changed
        assertEquals(emptyList<Long>(), secondAlarms(context).map { it.doseId })
        assertEquals(2, allAlarms(context).size)
    }

    @Test @Config(shadows = [NoSecondAlarms::class])
    fun aRefusedSecondAlarmIsNoFailure() {
        assertTrue(AlarmScheduler.schedule(context, 7, now + 60_000, "Med", ""))

        assertEquals(listOf(now + 60_000), allAlarms(context).map { it.triggerAtTime })
        assertTrue(DeviceStorage.prefs(context, "dosekeeper_armed_alarms").contains("7")) // a restart sets it again
    }

    /** Android at its limit of alarms per app, just before the second one. */
    @Implements(AlarmManager::class)
    class NoSecondAlarms : ShadowAlarmManager() {
        @Implementation
        override fun setAlarmClock(info: AlarmManager.AlarmClockInfo, operation: PendingIntent) {
            check(shadowOf(operation).savedIntent.action != "dev.susiee.dosekeeper.ALARM_FIRE_AGAIN") { "500 alarms" }
            super.setAlarmClock(info, operation)
        }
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

    private fun alarm(doseId: Long) = ringAlarms(context).single { it.doseId == doseId }

    /** A copy: Android sends the alarm as it is now, whatever the app does to it afterwards. */
    private fun sent(doseId: Long) = Intent(alarm(doseId).intent)

    private fun sentAgain(doseId: Long) = Intent(secondAlarms(context).single { it.doseId == doseId }.intent)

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
