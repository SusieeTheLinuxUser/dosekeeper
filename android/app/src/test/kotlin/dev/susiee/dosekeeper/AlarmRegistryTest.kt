package dev.susiee.dosekeeper

import android.app.AlarmManager
import android.content.Context
import android.content.ContextWrapper
import android.content.SharedPreferences
import android.os.UserManager
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/**
 * The armed-alarm registry (AlarmScheduler) that BootReceiver re-arms from after a restart.
 * It must live in device-protected storage, so it can be read before the first unlock,
 * and must match what's actually armed.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class AlarmRegistryTest {
    private val registryName = "dosekeeper_armed_alarms"
    private lateinit var context: Context
    private lateinit var alarms: AlarmManager

    @Before fun setUp() {
        context = RuntimeEnvironment.getApplication()
        alarms = context.getSystemService(AlarmManager::class.java)
        DeviceStorage.migrated.clear() // process-wide; a fresh install-update each test
    }

    private fun deviceRegistry() =
        context.createDeviceProtectedStorageContext().getSharedPreferences(registryName, 0)

    private fun entry(id: Long) = JSONObject(deviceRegistry().getString(id.toString(), null)!!)

    private fun prefsFile(c: Context, name: String) = java.io.File(c.dataDir, "shared_prefs/$name.xml")

    /** What's armed: dose alarm trigger times (setAlarmClock). */
    private fun armed() = ringAlarms(context).map { it.triggerAtTime }.sorted()

    /** A restart: Android drops every alarm, the registry file stays. */
    private fun reboot() = shadowOf(alarms).scheduledAlarms.forEach { alarms.cancel(it.operation!!) }

    @Test fun storageIsReallySeparate() {
        assertNotEquals(
            prefsFile(context, registryName),
            prefsFile(context.createDeviceProtectedStorageContext(), registryName),
        )
    }

    @Test fun scheduleWritesOnlyTheLabelAndTimesToDeviceStorage() {
        val at = System.currentTimeMillis() + 60_000
        assertTrue(AlarmScheduler.schedule(context, 11, at, "Med", "1 pill"))

        assertEquals(at, entry(11).getLong("armedAt")) // when the alarm is set to fire
        assertEquals(at, entry(11).getLong("triggerAt")) // ring start: the 2 h grace counts from it
        assertEquals("Med", entry(11).getString("medName"))
        assertEquals("1 pill", entry(11).getString("dosage"))
        // Readable before unlock: nothing beyond what ringing needs.
        assertEquals(
            setOf("armedAt", "snoozedUntil", "triggerAt", "medName", "dosage"),
            entry(11).keys().asSequence().toSet(),
        )
        assertFalse(context.getSharedPreferences(registryName, 0).contains("11"))
        assertEquals(listOf(at), armed())
    }

    @Test fun anArmedAlarmIsOnDiskBeforeScheduleReturns() {
        // Snooze saves its SNOOZE record right after this. If the alarm reached the disk
        // only later, a power cut in between kept the record but lost the snooze alarm.
        // Robolectric writes apply() at once, so count apply() calls instead: on a phone
        // it writes about 100 ms later.
        val registry = CountingRegistry()

        AlarmScheduler.schedule(registry.context, 14, System.currentTimeMillis() + 600_000, "Snoozed", "")

        assertTrue(registry.real.contains("14"))
        assertEquals(0, registry.applied)
    }

    @Test fun aCancelledAlarmIsOffDiskBeforeDisarmReturns() {
        // Taken on Today disarms the dose. If the removal reached the disk only later, a
        // power cut in between kept the entry, and the reboot re-armed a taken dose.
        // Robolectric writes apply() at once, so count apply() calls instead.
        val registry = CountingRegistry()
        AlarmScheduler.schedule(registry.context, 16, System.currentTimeMillis() + 600_000, "Taken", "")

        AlarmScheduler.disarm(registry.context, 16)

        assertFalse(registry.real.contains("16"))
        assertEquals(0, registry.applied)
    }

    @Test fun aFailedRegistryWriteIsRetriedAndAnUnchangedOneIsSkipped() {
        val registry = CountingRegistry()
        val at = System.currentTimeMillis() + 600_000
        registry.failCommits = true // e.g. disk full
        AlarmScheduler.schedule(registry.context, 15, at, "M", "")
        registry.failCommits = false

        AlarmScheduler.schedule(registry.context, 15, at, "M", "") // the next sync
        AlarmScheduler.schedule(registry.context, 15, at, "M", "") // and the one after

        assertEquals(2, registry.commits)
        assertEquals(at, entry(15).getLong("triggerAt"))
    }

    /** The registry file, counting apply() and commit() calls; commit() can be made to fail. */
    private inner class CountingRegistry(private val file: String = registryName) {
        private val device = this@AlarmRegistryTest.context.createDeviceProtectedStorageContext()
        val real: SharedPreferences = device.getSharedPreferences(file, 0)
        var applied = 0
        var commits = 0
        var failCommits = false
        private val counting = object : SharedPreferences by real {
            override fun edit(): SharedPreferences.Editor {
                val editor = real.edit()
                return object : SharedPreferences.Editor by editor {
                    override fun putLong(key: String?, value: Long): SharedPreferences.Editor {
                        editor.putLong(key, value)
                        return this
                    }
                    override fun putString(key: String?, value: String?): SharedPreferences.Editor {
                        editor.putString(key, value)
                        return this
                    }
                    override fun remove(key: String?): SharedPreferences.Editor {
                        editor.remove(key)
                        return this
                    }
                    override fun apply() { applied++; editor.apply() }
                    override fun commit(): Boolean {
                        commits++
                        // Like a failed disk write: the in-memory copy changes anyway.
                        if (failCommits) { editor.apply(); return false }
                        return editor.commit()
                    }
                }
            }
        }
        val context = object : ContextWrapper(this@AlarmRegistryTest.context) {
            override fun getApplicationContext(): Context = this
            override fun createDeviceProtectedStorageContext() = object : ContextWrapper(device) {
                override fun getSharedPreferences(name: String, mode: Int) =
                    if (name == file) counting else super.getSharedPreferences(name, mode)
            }
        }
    }

    @Test fun registryFollowsRescheduleCancelAndFire() {
        val now = System.currentTimeMillis()
        AlarmScheduler.schedule(context, 12, now + 1_000_000, "A", "")
        AlarmScheduler.schedule(context, 12, now + 2_000_000, "B", "2") // edited: same dose, new time
        assertEquals(now + 2_000_000, entry(12).getLong("triggerAt"))
        assertEquals(listOf(now + 2_000_000), armed())

        AlarmScheduler.disarm(context, 12)
        assertFalse(deviceRegistry().contains("12"))
        assertEquals(emptyList<Long>(), armed())

        AlarmScheduler.schedule(context, 13, now + 3_000_000, "C", "")
        AlarmScheduler.forget(context, 13) // AlarmReceiver: it fired
        assertFalse(deviceRegistry().contains("13"))
    }

    @Test fun firedEventsRemainUntilAcknowledgedAndNewerFiresArePreserved() {
        val prefs = DeviceStorage.prefs(context, BootReceiver.PREFS)
        val key = "${AlarmReceiver.KEY_FIRED_PREFIX}21"
        prefs.edit().putLong(key, 100L).commit()

        assertEquals(listOf(mapOf("doseId" to 21L, "firedAt" to 100L)), FiredAlarmEvents.read(context))
        assertEquals(100L, prefs.getLong(key, 0L)) // a sync can still fail to write SQLite

        prefs.edit().putLong(key, 200L).commit() // the same dose fired again while the old row was processed
        assertFalse(FiredAlarmEvents.ack(context, 21L, 100L))
        assertEquals(200L, prefs.getLong(key, 0L))
        assertTrue(FiredAlarmEvents.ack(context, 21L, 200L))
        assertFalse(prefs.contains(key))
    }

    @Test fun firedEventsSurviveFailedMigrationAndReadTheEarliestCopyFirst() {
        val key = "${AlarmReceiver.KEY_FIRED_PREFIX}22"
        context.getSharedPreferences(BootReceiver.PREFS, 0).edit().clear().commit()
        context.createDeviceProtectedStorageContext()
            .getSharedPreferences(BootReceiver.PREFS, 0).edit().clear().commit()
        context.getSharedPreferences(BootReceiver.PREFS, 0).edit().putLong(key, 100L).commit()
        DeviceStorage.movePreferencesForTest = { _, _, _ -> false }
        try {
            DeviceStorage.prefs(context, BootReceiver.PREFS)
        } finally {
            DeviceStorage.movePreferencesForTest = null
        }
        DeviceStorage.prefs(context, BootReceiver.PREFS).edit().putLong(key, 200L).commit()

        val devicePrefs = context.createDeviceProtectedStorageContext()
            .getSharedPreferences(BootReceiver.PREFS, 0)
        val credentialPrefs = context.getSharedPreferences(BootReceiver.PREFS, 0)
        assertEquals(listOf(mapOf("doseId" to 22L, "firedAt" to 100L)), FiredAlarmEvents.read(context))
        assertTrue(FiredAlarmEvents.ack(context, 22L, 100L))
        assertFalse(credentialPrefs.contains(key))
        assertEquals(200L, devicePrefs.getLong(key, 0L))
        assertEquals(listOf(mapOf("doseId" to 22L, "firedAt" to 200L)), FiredAlarmEvents.read(context))
        assertTrue(FiredAlarmEvents.ack(context, 22L, 200L))
    }

    @Test fun rearmAfterRebootRingsLateDosesAndDropsMissedOnes() {
        val now = System.currentTimeMillis()
        AlarmScheduler.schedule(context, 1, now + 60_000, "Future", "")
        AlarmScheduler.schedule(context, 2, now - 60_000, "Late", "") // due while the phone was off
        AlarmScheduler.schedule(context, 3, now - 2 * 60 * 60 * 1000L - 60_000, "Missed", "") // > 2 h
        reboot()
        assertEquals(emptyList<Long>(), armed())

        AlarmScheduler.rearmAll(context, now)

        assertEquals(listOf(now + 10_000, now + 60_000), armed())
        // Its ring start stays the dose time, so the 2 h missed grace still counts from it.
        assertEquals(now - 60_000, entry(2).getLong("triggerAt"))
        assertFalse(deviceRegistry().contains("3"))
    }

    @Test fun setAgainADoseNeverRingsLater() {
        // Any app can send the quick-start messages. With one every few seconds, no dose ever rang.
        val now = System.currentTimeMillis() + 600_000 // 10 minutes ahead: a slow computer can't catch up with it
        val start = now - 660_000 // really a minute ago
        AlarmScheduler.schedule(context, 1, now + 4_000, "On time", "")
        AlarmScheduler.schedule(context, 2, now + 5_000, "Snoozed", "", ringStart = start, snoozedUntil = now + 5_000)
        AlarmScheduler.schedule(context, 3, start, "Late", "") // due while the phone was off
        RingingDoseStore(context).add(AlarmService.Due(4, "Cut off", "", start)) // rang when it went off
        val rings = listOf(now + 4_000, now + 5_000, now + 10_000, now + 10_000)
        reboot()

        AlarmScheduler.rearmAll(context, now) // before the unlock
        assertEquals(rings, armed())
        AlarmScheduler.rearmAll(context, now + 3_000) // after it, or from another app
        assertEquals(rings, armed())

        reboot() // still set each time: the alarm itself can be gone
        AlarmScheduler.rearmAll(context, now + 3_000)
        assertEquals(rings, armed())
    }

    @Test fun aSyncNeverMakesALateDoseRingLater() {
        // Those messages start a sync too, and every sync sets a late dose for 10 s from then.
        val now = System.currentTimeMillis() + 600_000 // see above
        for (syncAt in listOf(now, now + 3_000)) {
            val late = mapOf("doseId" to 5L, "triggerAt" to syncAt + 10_000, "ringStart" to now - 660_000)
            val result = ChannelResult()
            AlarmChannel.handle(context, MethodCall("scheduleDose", late), result)
            assertFalse(result.failed)
        }

        assertEquals(listOf(now + 10_000), armed())
        // The alarm knows its own time too: a Taken after that must silence it (answeredOnItsWay).
        assertEquals(now + 10_000, ringAlarms(context).single().intent.getLongExtra("armedAt", 0))
    }

    @Test fun inItsLastSecondsAnAlarmIsLeftAloneAndGetsASpare() {
        // Android sets no alarm less than 5 s ahead. Set again then, it came 5 s later each time.
        val due = System.currentTimeMillis() + 5_500
        AlarmScheduler.schedule(context, 6, due, "Med", "")
        val first = ringAlarms(context).single()
        AlarmScheduler.rearmAll(context)

        assertEquals(listOf(due, due), armed())
        val spare = ringAlarms(context).single { it !== first } // so the first is still the same one
        // It knows that time too: a Taken after it must silence the spare (answeredOnItsWay).
        assertEquals(due, shadowOf(spare.operation).savedIntent.getLongExtra("armedAt", 0))

        AlarmScheduler.schedule(context, 6, due, "Med", "2 pills") // a new dosage: the first alarm must say it too
        assertEquals("2 pills", shadowOf(first.operation).savedIntent.getStringExtra("dosage"))

        assertTrue(AlarmScheduler.cancel(context, 6)) // taken a moment before
        assertEquals(emptyList<Long>(), armed())
    }

    @Test fun anEditInTheLastSecondsUpdatesTheSpareAndTheRestartRecordToo() {
        val now = System.currentTimeMillis()
        val at = now + 5_500
        val start = now - 60_000
        AlarmScheduler.schedule(context, 6, at, "Old", "1", start, at)
        AlarmScheduler.rearmAll(context, now)
        val before = allAlarms(context).toList()
        assertEquals(listOf(at, at), armed())

        AlarmScheduler.refreshSnooze(context, 6, "Edited", "")

        val edited = AlarmService.Due(6, "Edited", "", start, at)
        assertEquals(before.size, allAlarms(context).size)
        for (alarm in before) {
            assertTrue(allAlarms(context).any { it === alarm })
            assertEquals(edited, AlarmService.dueFrom(alarm.intent))
        }
        assertEquals("Edited", entry(6).getString("medName"))
        assertEquals("", entry(6).getString("dosage"))
        assertEquals(at, entry(6).getLong("armedAt"))
        reboot()
        AlarmScheduler.rearmAll(context, now)
        assertEquals(listOf(at), armed())
        assertEquals(edited, AlarmService.dueFrom(ringAlarms(context).single().intent))
    }

    @Test fun editingASnoozeAfterUndoKeepsTheLaterAnswerTimeOnlyOnTheIntent() {
        val now = System.currentTimeMillis()
        val deadline = now + 60_000
        val answeredAt = now + 3_600_000 // the clock was ahead when the dose was answered
        DeviceStorage.prefs(context, "dosekeeper_answered_doses").edit().putLong("7", answeredAt).commit()
        AlarmScheduler.schedule(context, 7, deadline, "Old", "1", now - 60_000, deadline)

        AlarmScheduler.refreshSnooze(context, 7, "Edited", "2")

        val alarm = ringAlarms(context).single()
        assertEquals("Edited", AlarmService.dueFrom(alarm.intent).name)
        assertEquals(answeredAt, alarm.intent.getLongExtra("armedAt", 0L))
        assertFalse(AlarmScheduler.answeredOnItsWay(context, alarm.intent))
        assertEquals(deadline, alarm.triggerAtTime)
        assertEquals(deadline, entry(7).getLong("armedAt"))
        assertEquals(deadline, entry(7).getLong("snoozedUntil"))
    }

    @Test fun aLabelUpdateCannotArmAnAlarmOrChangeAnOrdinaryOrEndedRing() {
        val now = System.currentTimeMillis()
        val at = now + 60_000
        AlarmScheduler.schedule(context, 1, at, "Ordinary", "")
        AlarmScheduler.schedule(context, 2, now - 1_000, "Ended", "", now - 60_000, now - 1_000)
        AlarmScheduler.schedule(context, 3, at, "Answered", "", now - 60_000, at)
        AlarmScheduler.cancel(context, 3)
        assertTrue(AlarmScheduler.snoozedDoseIds(context).isEmpty())
        val before = armed()
        for (id in 1L..4L) AlarmScheduler.refreshSnooze(context, id, "Edited", "2")
        assertEquals(before, armed())
        assertEquals("Ordinary", entry(1).getString("medName"))
        assertEquals("Ended", entry(2).getString("medName"))
        assertFalse(deviceRegistry().contains("3"))
        assertFalse(deviceRegistry().contains("4"))
        assertTrue(allAlarms(context).none { AlarmService.dueFrom(it.intent).name == "Edited" })
    }

    @Test fun aSavedDeadlineAloneDoesNotBringBackAnAlarmOnEdit() {
        val now = System.currentTimeMillis()
        val at = now + 60_000
        AlarmScheduler.schedule(context, 4, at, "Old", "1", now - 60_000, at)
        for (alarm in allAlarms(context).toList()) {
            val operation = alarm.operation!!
            alarms.cancel(operation)
            operation.cancel()
        }

        AlarmScheduler.refreshSnooze(context, 4, "Edited", "2")

        assertTrue(allAlarms(context).isEmpty())
        assertEquals("Old", entry(4).getString("medName"))
    }

    @Test fun aRestartInTheLastSecondsStillRings() {
        val due = System.currentTimeMillis() + 5_500
        AlarmScheduler.schedule(context, 6, due, "Med", "")
        reboot()

        AlarmScheduler.rearmAll(context)

        assertEquals(listOf(due), armed())
        // Android can send it up to 5 s late. A message in between sets the dose for 10 s later, and the spare stays.
        deviceRegistry().edit().putString("6", entry(6).put("armedAt", due - 10_000).toString()).commit() // so it's past
        AlarmScheduler.rearmAll(context)
        assertEquals(due, armed().first())
    }

    @Test fun exactAlarmAccessGrantedAgainRearmsTheDeletedAlarms() {
        // Android 12: revoking "Alarms & reminders" deletes the app's exact alarms;
        // granting it again sends this broadcast, and nothing re-armed them before.
        val now = System.currentTimeMillis()
        AlarmScheduler.schedule(context, 1, now + 60_000, "Future", "")
        reboot() // the revoke's deletion looks the same: alarms gone, registry kept

        BootReceiver().onReceive(
            context,
            android.content.Intent(AlarmManager.ACTION_SCHEDULE_EXACT_ALARM_PERMISSION_STATE_CHANGED),
        )

        assertTrue(armed().contains(now + 60_000))
        // Not a boot: the "boot re-arm never ran" baseline is left alone.
        assertFalse(DeviceStorage.prefs(context, BootReceiver.PREFS).contains(BootReceiver.KEY_BOOT_COUNT))
    }

    @Test fun aGoogleRestoreArmsTheDailySyncEvenWithNothingToRearm() {
        // A restored registry older than the grace re-arms nothing; without the daily
        // net no sync would ever run until the app was opened.
        val agent = GoogleBackupAgent()
        android.content.ContextWrapper::class.java
            .getDeclaredMethod("attachBaseContext", Context::class.java)
            .apply { isAccessible = true }
            .invoke(agent, context)
        val before = System.currentTimeMillis()

        agent.onRestoreFinished()

        assertTrue(armed().any { it >= before + 24 * 60 * 60 * 1000L })
    }

    @Test fun rearmAfterRebootRearmsASnoozeAtItsDeadlineNotAtTheRingStart() {
        val now = System.currentTimeMillis()
        val ringStart = now - 60_000 // the dose came due a minute ago
        val snoozeDeadline = now + 600_000 // snoozed 10 min out
        AlarmScheduler.schedule(context, 4, snoozeDeadline, "Snoozed", "", ringStart = ringStart)
        reboot()
        assertEquals(emptyList<Long>(), armed())

        AlarmScheduler.rearmAll(context, now)

        // Re-armed at the snooze deadline, not ~10 s after boot (the ring start).
        assertEquals(listOf(snoozeDeadline), armed())
        // Both fields survive: the deadline to re-arm at, the ring start for the 2 h grace.
        assertEquals(snoozeDeadline, entry(4).getLong("armedAt"))
        assertEquals(ringStart, entry(4).getLong("triggerAt"))
    }

    private class ChannelResult : MethodChannel.Result {
        var failed = false
        override fun success(result: Any?) { failed = false }
        override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) { failed = true }
        override fun notImplemented() = error("missing method")
    }

    @Test fun explicitCancellationReportsFailedRegistryRemoval() {
        val storage = CountingRegistry()
        AlarmScheduler.schedule(context, 9, System.currentTimeMillis() + 600_000, "Later", "")
        storage.failCommits = true
        val result = ChannelResult()
        AlarmChannel.handle(storage.context, MethodCall("cancelDose", mapOf("doseId" to 9L)), result)
        assertTrue(result.failed)
    }

    @Test fun olderCredentialAnswerCannotHideOrOutliveANewerSnooze() {
        val now = System.currentTimeMillis()
        val native = DeviceStorage.prefs(context, BootReceiver.PREFS)
        val old = context.getSharedPreferences(BootReceiver.PREFS, 0)
        old.edit().putString("pending_action_9", "TAKEN").putLong("pending_action_at_9", now - 3000).commit()
        native.edit().putString("pending_action_9", "SNOOZE").putLong("pending_action_at_9", now - 2000)
            .putLong("pending_action_snooze_until_9", now - 1000).commit()
        val due = AlarmService.Due(9, "Later", "", now - 600_000, now - 1000)
        assertEquals(listOf(due), RingingDoseStore(context).readd(due, now))
        val call = MethodCall("ackPendingAction", mapOf("doseId" to 9L, "at" to now - 2000))
        AlarmChannel.handle(context, call, ChannelResult())
        assertFalse(old.contains("pending_action_9"))
        assertFalse(native.contains("pending_action_9"))
    }

    @Test fun failedRegistryCleanupKeepsAnswer() = checkFailedCleanup(registryName)
    @Test fun failedRingingCleanupKeepsAnswer() = checkFailedCleanup("dosekeeper_ringing_doses")
    @Test fun failedMarkerWriteKeepsAnswer() = checkFailedCleanup("dosekeeper_answered_doses")

    private fun checkFailedCleanup(file: String) {
        val now = System.currentTimeMillis()
        val storage = CountingRegistry(file)
        val prefs = DeviceStorage.prefs(context, BootReceiver.PREFS)
        AlarmScheduler.schedule(context, 9, now + 600_000, "Later", "",
            ringStart = now - 60_000, snoozedUntil = now + 600_000)
        prefs.edit().putString("pending_action_9", "TAKEN").putLong("pending_action_at_9", now).commit()
        val call = MethodCall("ackPendingAction", mapOf("doseId" to 9L, "at" to now))
        var failed = false
        val result = object : MethodChannel.Result {
            override fun success(result: Any?) { failed = false }
            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) { failed = true }
            override fun notImplemented() = error("ackPendingAction missing")
        }
        storage.failCommits = true
        AlarmChannel.handle(storage.context, call, result)
        assertEquals("TAKEN", prefs.getString("pending_action_9", null))
        assertTrue(failed)
        storage.failCommits = false
        AlarmChannel.handle(storage.context, call, result)
        assertFalse(failed)
        assertFalse(prefs.contains("pending_action_9"))
        assertFalse(deviceRegistry().contains("9"))
    }

    @Test fun retainedCredentialAnswerPreventsSnoozeRecovery() {
        val now = System.currentTimeMillis()
        AlarmScheduler.schedule(context, 9, now - 1000, "Later", "",
            ringStart = now - 600_000, snoozedUntil = now - 1000)
        context.getSharedPreferences(BootReceiver.PREFS, 0).edit()
            .putString("pending_action_9", "SKIPPED").putLong("pending_action_at_9", now - 2000).commit()
        reboot()
        AlarmScheduler.rearmAll(context, now)
        assertEquals(emptyList<Long>(), armed())
    }

    @Test fun acknowledgingAnswersFinishesInterruptedCancellationButKeepsSnoozes() {
        val now = System.currentTimeMillis()
        val deadline = now + 600_000
        val prefs = DeviceStorage.prefs(context, BootReceiver.PREFS)
        val result = object : MethodChannel.Result {
            override fun success(result: Any?) { assertEquals(true, result) }
            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                error(errorCode)
            }
            override fun notImplemented() = error("ackPendingAction missing")
        }
        for ((id, action) in listOf(9L to "TAKEN", 10L to "SKIPPED", 11L to "SNOOZE", 12L to "TAKEN")) {
            AlarmScheduler.schedule(context, id, deadline, "Later", "",
                ringStart = now - 60_000, snoozedUntil = deadline)
            // Process died after saving the answer, before cancelling the alarm.
            // For 12 the sync is acknowledging an older action.
            prefs.edit().putString("pending_action_$id", action)
                .putLong("pending_action_at_$id", if (id == 12L) now + 1 else now).commit()
            val call = MethodCall("ackPendingAction", mapOf("doseId" to id, "at" to now))
            assertTrue(AlarmChannel.handle(context, call, result))
            assertEquals(id == 12L, prefs.contains("pending_action_$id"))
        }
        assertEquals(listOf(deadline, deadline), armed())
        assertEquals(setOf("11", "12"), deviceRegistry().all.keys)
    }

    @Test fun secondRecoveryCannotExtendAnExpiredSnooze() {
        val now = System.currentTimeMillis()
        val deadline = now - AlarmScheduler.LATE_RING_WINDOW_MS + 5_000
        AlarmScheduler.schedule(context, 9, deadline, "Late", "",
            ringStart = deadline - 600_000, snoozedUntil = deadline)
        reboot()
        AlarmScheduler.rearmAll(context, now)
        assertEquals(listOf(now + 10_000), armed())

        AlarmScheduler.rearmAll(context, now + 6_000)
        assertEquals(emptyList<Long>(), armed())
        assertFalse(deviceRegistry().contains("9"))
    }

    @Test fun expiredSnoozeDeliveryDoesNotStartTheRingingService() {
        val deadline = System.currentTimeMillis() - AlarmScheduler.LATE_RING_WINDOW_MS - 1_000
        val intent = android.content.Intent()
            .putExtra(AlarmScheduler.EXTRA_DOSE_ID, 9L)
            .putExtra(AlarmScheduler.EXTRA_TRIGGER_AT, deadline - 600_000)
            .putExtra(AlarmScheduler.EXTRA_SNOOZED_UNTIL, deadline)
        AlarmReceiver().onReceive(context, intent)
        assertEquals(null, shadowOf(RuntimeEnvironment.getApplication()).nextStartedService)
    }

    @Test fun restartAfterAnswerCommitBeforeCancellationDoesNotRecoverSnooze() {
        val now = System.currentTimeMillis()
        val deadline = now - 60_000
        val start = now - AlarmScheduler.LATE_RING_WINDOW_MS - 300_000
        val prefs = DeviceStorage.prefs(context, BootReceiver.PREFS)
        for ((id, action) in listOf(9L to "TAKEN", 10L to "SKIPPED", 11L to "SNOOZE")) {
            AlarmScheduler.schedule(context, id, deadline, "Late", "",
                ringStart = start, snoozedUntil = deadline)
            prefs.edit().putString("pending_action_$id", action)
                .putLong("pending_action_at_$id", deadline - 120_000).commit()
        }
        reboot()
        AlarmScheduler.rearmAll(context, now)
        assertEquals(listOf(now + 10_000), armed())
        assertEquals(setOf("11"), deviceRegistry().all.keys)
    }

    @Test fun rebootDoesNotRenewAnExpiredSnooze() {
        val now = System.currentTimeMillis()
        val deadline = now - AlarmScheduler.LATE_RING_WINDOW_MS - 60_000L
        AlarmScheduler.schedule(context, 8, deadline, "Expired", "",
            ringStart = deadline - 600_000L, snoozedUntil = deadline)
        reboot()

        AlarmScheduler.rearmAll(context, now)

        assertEquals(emptyList<Long>(), armed())
        assertFalse(deviceRegistry().contains("8"))
    }

    @Test fun rebootJustAfterALateSnoozeDeadlineStillRingsIt() {
        val now = System.currentTimeMillis()
        val start = now - AlarmScheduler.LATE_RING_WINDOW_MS - 5 * 60_000L
        val deadline = now - 60_000L
        AlarmScheduler.schedule(context, 7, deadline, "Snoozed", "", ringStart = start, snoozedUntil = deadline)
        reboot()

        AlarmScheduler.rearmAll(context, now)

        assertEquals(listOf(now + 10_000), armed())
        assertEquals(start, entry(7).getLong("triggerAt"))
        assertEquals(deadline, entry(7).getLong("snoozedUntil"))
    }

    @Test fun aSnoozePastTheGraceIsDroppedAtRebootEvenThoughItsDeadlineWasLater() {
        val now = System.currentTimeMillis()
        val ringStart = now - 2 * 60 * 60 * 1000L - 60_000 // > 2 h ago: the dose is missed
        val snoozeDeadline = ringStart + 30 * 60 * 1000L // still ahead of the ring start
        AlarmScheduler.schedule(context, 5, snoozeDeadline, "Old", "", ringStart = ringStart)
        reboot()

        AlarmScheduler.rearmAll(context, now)

        assertEquals(emptyList<Long>(), armed())
        assertFalse(deviceRegistry().contains("5"))
    }

    @Test fun aSnoozeWhoseDeadlineIsStillAheadSurvivesRebootEvenPastTheGrace() {
        val now = System.currentTimeMillis()
        val ringStart = now - 2 * 60 * 60 * 1000L - 60_000 // past the 2 h grace
        val snoozeDeadline = now + 5 * 60 * 1000L // but the snooze deadline is ahead
        AlarmScheduler.schedule(context, 6, snoozeDeadline, "Snoozed", "", ringStart = ringStart)
        reboot()

        AlarmScheduler.rearmAll(context, now)

        // Kept and re-armed at the deadline: without the reboot the snooze rings then too.
        assertEquals(listOf(snoozeDeadline), armed())
        assertEquals(ringStart, entry(6).getLong("triggerAt")) // grace still counts from the dose
    }

    @Test fun rearmWorksBeforeTheFirstUnlock() {
        val now = System.currentTimeMillis()
        AlarmScheduler.schedule(context, 88, now + 60_000, "M", "")
        reboot()
        shadowOf(context.getSystemService(UserManager::class.java)).setUserUnlocked(false)
        assertFalse(DeviceStorage.isUnlocked(context))

        AlarmScheduler.rearmAll(context, now)

        assertEquals(listOf(now + 60_000), armed())
    }

    @Test fun existingInstallsKeepTheirData() {
        val name = "migration_test_prefs" // its own name: DeviceStorage migrates each name once
        context.getSharedPreferences(name, 0).edit().putString("77", "{\"triggerAt\":123}").commit()

        assertTrue(DeviceStorage.prefs(context, name).contains("77"))
        assertFalse(prefsFile(context, name).exists())
    }

    @Test fun firstUseMovesEveryFileTogether() {
        context.getSharedPreferences(BootReceiver.PREFS, 0).edit().putString("pending_action_5", "TAKEN").commit()
        context.getSharedPreferences("dosekeeper_settings", 0).edit().putInt("snooze_minutes", 15).commit()

        DeviceStorage.prefs(context, "dosekeeper_armed_alarms") // the update's re-arm

        assertFalse(prefsFile(context, BootReceiver.PREFS).exists())
        assertEquals(15, SnoozePrefs.snoozeMinutes(context))
        assertEquals("TAKEN", DeviceStorage.prefs(context, BootReceiver.PREFS).getString("pending_action_5", null))
    }

    @Test fun aFailedMoveCanNeverOverwriteNewerDataLater() {
        val de = context.createDeviceProtectedStorageContext()
        context.getSharedPreferences(BootReceiver.PREFS, 0).edit()
            .putString("pending_action_9", "TAKEN").putLong("pending_action_at_9", 123L)
            .putString("stale", "x").commit()
        DeviceStorage.movePreferencesForTest = { _, _, _ -> false }
        try {
            DeviceStorage.prefs(context, BootReceiver.PREFS)
        } finally {
            DeviceStorage.movePreferencesForTest = null
        }
        assertTrue(prefsFile(context, BootReceiver.PREFS).exists()) // source retained on failed move
        de.getSharedPreferences(BootReceiver.PREFS, 0).edit().putString("pending_action_10", "SNOOZE").commit()

        DeviceStorage.migrated.clear() // a new process
        val prefs = DeviceStorage.prefs(context, BootReceiver.PREFS)

        assertEquals("SNOOZE", prefs.getString("pending_action_10", null))
        val persisted = prefsFile(de, BootReceiver.PREFS).readText()
        assertTrue(persisted.contains("pending_action_10"))
        assertFalse(persisted.contains("stale"))
    }

    @Test fun noMigrationWhileLocked() {
        val name = "migration_locked_test_prefs"
        context.getSharedPreferences(name, 0).edit().putString("k", "v").commit()
        val um = shadowOf(context.getSystemService(UserManager::class.java))

        um.setUserUnlocked(false)
        assertFalse(DeviceStorage.prefs(context, name).contains("k"))
        assertTrue(prefsFile(context, name).exists())

        um.setUserUnlocked(true) // retried at the next call once unlocked
        assertTrue(DeviceStorage.prefs(context, name).contains("k"))
    }
}
