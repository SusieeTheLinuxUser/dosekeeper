package dev.susiee.dosekeeper

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.content.SharedPreferences
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/**
 * The 2026-12-07 whole-app audit's native fixes: a fire's records land durably and in
 * the ringing store before the registry entry goes; a missed-notification Taken/Skip is
 * committed and disarms; a fired record in either prefs copy stops a re-arm; a blocked
 * "Medication alarms" channel is detectable.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class AlarmPathFixesTest {
    private lateinit var context: Context

    @Before fun setUp() {
        context = RuntimeEnvironment.getApplication()
        DeviceStorage.migrated.clear() // process-wide; a fresh install-update each test
        ringingStoreUncommitted = false // process-wide like migrated
    }

    private fun devicePrefs(name: String) =
        context.createDeviceProtectedStorageContext().getSharedPreferences(name, 0)

    @Test fun aFireIsRecordedInTheRingingStoreBeforeTheRegistryEntryGoes() {
        val now = System.currentTimeMillis()
        assertTrue(AlarmScheduler.schedule(context, 7, now + 60_000, "Med", "1"))
        val intent = Intent(context, AlarmReceiver::class.java)
            .putExtra(AlarmScheduler.EXTRA_DOSE_ID, 7L)
            .putExtra(AlarmScheduler.EXTRA_MED_NAME, "Med")
            .putExtra(AlarmScheduler.EXTRA_DOSAGE, "1")
            .putExtra(AlarmScheduler.EXTRA_TRIGGER_AT, now - 1_000)

        AlarmReceiver.recordFired(context, intent)

        // The fired record is persisted...
        assertTrue(DeviceStorage.prefs(context, BootReceiver.PREFS).contains("fired_at_7"))
        // ...the registry entry is gone (fired: nothing left to re-arm)...
        assertFalse(devicePrefs("dosekeeper_armed_alarms").contains("7"))
        // ...but the ringing store has the dose, so a reboot or package replace landing
        // in the old forget()-before-store-write gap still re-arms the ring.
        val ringing = RingingDoseStore(context).restore(now)
        assertEquals(listOf(7L), ringing.map { it.id })
        assertEquals(now - 1_000, ringing.single().triggerAt)
    }

    @Test fun aSnoozeBeforeUnlockKeepsTheFirstUnacknowledgedFireTime() {
        val first = System.currentTimeMillis() - 600_000
        val prefs = DeviceStorage.prefs(context, BootReceiver.PREFS)
        prefs.edit().putLong("fired_at_7", first).commit()
        val intent = Intent(context, AlarmReceiver::class.java)
            .putExtra(AlarmScheduler.EXTRA_DOSE_ID, 7L)
            .putExtra(AlarmScheduler.EXTRA_TRIGGER_AT, first)
            .putExtra(AlarmScheduler.EXTRA_SNOOZED_UNTIL, first + 600_000)

        AlarmReceiver.recordFired(context, intent)

        assertEquals(first, prefs.getLong("fired_at_7", 0L))
    }

    @Test fun aNotificationTakenIsRecordedAndDisarmsTheDose() {
        val now = System.currentTimeMillis()
        assertTrue(AlarmScheduler.schedule(context, 7, now + 600_000, "Med", ""))
        val intent = Intent(context, OutstandingActionReceiver::class.java)
            .putExtra(AlarmScheduler.EXTRA_DOSE_ID, 7L)
            .putExtra(OutstandingNotifier.EXTRA_ACTION, OutstandingNotifier.ACTION_TAKEN)

        OutstandingActionReceiver().onReceive(context, intent)

        val prefs = DeviceStorage.prefs(context, BootReceiver.PREFS)
        assertEquals("TAKEN", prefs.getString("pending_action_7", null))
        assertTrue(prefs.contains("pending_action_at_7"))
        assertEquals(0, shadowOf(context.getSystemService(AlarmManager::class.java)).scheduledAlarms.size)
        assertFalse(devicePrefs("dosekeeper_armed_alarms").contains("7"))
    }

    @Test fun aFiredRecordSurvivingOnlyInTheCredentialCopyStillCounts() {
        DeviceStorage.migrated.add(BootReceiver.PREFS) // skip the move; test the raw copies
        val key = "${AlarmReceiver.KEY_FIRED_PREFIX}31"
        devicePrefs(BootReceiver.PREFS).edit().clear().commit()
        context.getSharedPreferences(BootReceiver.PREFS, 0).edit().putLong(key, 100L).commit()

        assertTrue(FiredAlarmEvents.hasFired(context, 31L))
        assertFalse(FiredAlarmEvents.hasFired(context, 32L))
    }

    @Test fun aDoseThatRangIsArmedOnlyWhenItMustRingAgain() {
        val now = System.currentTimeMillis()
        DeviceStorage.prefs(context, BootReceiver.PREFS).edit().putLong("fired_at_7", now - 60_000).commit()
        val alarms = shadowOf(context.getSystemService(AlarmManager::class.java))
        val answers = mutableListOf<Any?>()
        val result = object : MethodChannel.Result {
            override fun success(result: Any?) { answers += result }
            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) = error(errorCode)
            override fun notImplemented() = error("scheduleDose missing")
        }
        fun schedule(ringAgain: Boolean) {
            val args = mapOf(
                "doseId" to 7L, "triggerAt" to now + 10_000, "ringStart" to now - 60_000,
                "ringAgain" to ringAgain, "medName" to "Med", "dosage" to "",
            )
            AlarmChannel.handle(context, MethodCall("scheduleDose", args), result)
        }

        schedule(ringAgain = false) // it rang while this sync was running
        assertEquals(0, alarms.scheduledAlarms.size)
        schedule(ringAgain = true) // its answer was taken back
        assertEquals(1, alarms.scheduledAlarms.size)
        assertEquals(listOf<Any?>(true, true), answers)
    }

    @Test @Config(sdk = [31])
    fun appWideBlockingIsDetectedEvenBeforeRuntimeNotificationPermission() {
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        shadowOf(nm).setNotificationsEnabled(false)
        assertFalse(AlarmService.notificationsEnabled(context))
        shadowOf(nm).setNotificationsEnabled(true)
        assertTrue(AlarmService.notificationsEnabled(context))
    }

    @Test fun anEnabledOrMissingAlarmChannelIsNotBlocked() {
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        // No channel yet: it is created on the first ring, allowed by default.
        assertFalse(AlarmService.isChannelBlocked(context))
        nm.createNotificationChannel(
            NotificationChannel(AlarmService.CHANNEL_ID, "Medication alarms", NotificationManager.IMPORTANCE_HIGH),
        )
        assertFalse(AlarmService.isChannelBlocked(context))
    }

    // Separate test on purpose: Robolectric's shadow restores a deleted channel when it
    // is recreated, so delete-then-create-NONE in one test would not end up blocked.
    @Test fun aBlockedAlarmChannelIsDetected() {
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.createNotificationChannel(
            NotificationChannel(AlarmService.CHANNEL_ID, "Medication alarms", NotificationManager.IMPORTANCE_NONE),
        )
        assertTrue(AlarmService.isChannelBlocked(context))
    }

    @Test fun aLoweredAlarmChannelIsAlsoReported() {
        // Full-screen intents launch only from a HIGH+ channel: LOW/DEFAULT still rings
        // the audio but never takes over the lockscreen, so it must warn too.
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.createNotificationChannel(
            NotificationChannel(AlarmService.CHANNEL_ID, "Medication alarms", NotificationManager.IMPORTANCE_LOW),
        )
        assertTrue(AlarmService.isChannelBlocked(context))
    }

    @Test fun aFailedSaveWithNoStoredSnapshotKeepsTheTappedDosesButtons() {
        val now = System.currentTimeMillis()
        DeviceStorage.migrated.add(BootReceiver.PREFS) // skip the move; the raw prefs get wrapped below
        OutstandingNotifier.show(context, "1 dose missed", "Med", now, doseId = 7L)
        // A notification posted before snapshots existed: no last_* keys at all.
        DeviceStorage.prefs(context, BootReceiver.PREFS).edit()
            .remove("outstanding_last_title").remove("outstanding_last_text")
            .remove("outstanding_last_shown_at").remove("outstanding_last_dose_id")
            .commit()
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

        val failing = FailingCommitContext().wrapped
        val intent = Intent(failing, OutstandingActionReceiver::class.java)
            .putExtra(AlarmScheduler.EXTRA_DOSE_ID, 7L)
            .putExtra(OutstandingNotifier.EXTRA_ACTION, OutstandingNotifier.ACTION_TAKEN)
        OutstandingActionReceiver().onReceive(failing, intent)

        val posted = nm.activeNotifications.first { it.id == 4243 }
        val text = posted.notification.extras.getString(Notification.EXTRA_TEXT)!!
        assertTrue(text.contains("Couldn't save"))
        assertTrue(text.contains("Taken or Skip")) // the retry note, not the open-the-app one
        assertEquals(2, posted.notification.actions?.size ?: 0) // Taken + Skip kept
        // The re-post keeps the ORIGINAL delete intent, so a swipe still discards only
        // what the original notification listed -- not doses missed since it was posted.
        val deleteIntent = shadowOf(posted.notification.deleteIntent).savedIntent
        assertEquals(now, deleteIntent.getLongExtra(OutstandingNotifier.KEY_DISMISSED_THROUGH, -1L))
        // ...and it does not write a snapshot with a substituted shownAt.
        assertFalse(DeviceStorage.prefs(context, BootReceiver.PREFS).contains("outstanding_last_title"))
    }

    @Test fun twoConsecutiveFailedSavesOnAPreSnapshotNotificationNoteTheFailureOnce() {
        val now = System.currentTimeMillis()
        DeviceStorage.migrated.add(BootReceiver.PREFS) // skip the move; the raw prefs get wrapped below
        OutstandingNotifier.show(context, "1 dose missed", "Med", now, doseId = 7L)
        // A notification posted before snapshots existed: no last_* keys at all, and
        // the re-post writes none either, so every retry re-reads the posted text.
        DeviceStorage.prefs(context, BootReceiver.PREFS).edit()
            .remove("outstanding_last_title").remove("outstanding_last_text")
            .remove("outstanding_last_shown_at").remove("outstanding_last_dose_id")
            .commit()
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val failing = FailingCommitContext().wrapped
        val intent = Intent(failing, OutstandingActionReceiver::class.java)
            .putExtra(AlarmScheduler.EXTRA_DOSE_ID, 7L)
            .putExtra(OutstandingNotifier.EXTRA_ACTION, OutstandingNotifier.ACTION_TAKEN)

        OutstandingActionReceiver().onReceive(failing, intent)
        OutstandingActionReceiver().onReceive(failing, intent) // the retry fails again

        val posted = nm.activeNotifications.first { it.id == 4243 }
        val text = posted.notification.extras.getString(Notification.EXTRA_TEXT)!!
        assertEquals(1, text.split("Couldn't save that answer").size - 1) // the note appears once
        assertTrue(text.contains("tap Taken or Skip again"))
        assertEquals(2, posted.notification.actions?.size ?: 0) // Taken + Skip still armed
        // The original delete intent is still preserved across both retries.
        val deleteIntent = shadowOf(posted.notification.deleteIntent).savedIntent
        assertEquals(now, deleteIntent.getLongExtra(OutstandingNotifier.KEY_DISMISSED_THROUGH, -1L))
    }

    @Test fun theRingingEntryIsOnDiskBeforeTheRegistryEntryIsRemoved() {
        val now = System.currentTimeMillis()
        assertTrue(AlarmScheduler.schedule(context, 7, now + 60_000, "Med", "1"))
        DeviceStorage.migrated.add(BootReceiver.PREFS) // skip the move; the registry gets wrapped below
        var ringingHadDoseAtRemoval: Boolean? = null
        val observer = RegistryRemovalObserver {
            ringingHadDoseAtRemoval = RingingDoseStore(context).restore(now).any { it.id == 7L }
        }
        val intent = Intent(observer.context, AlarmReceiver::class.java)
            .putExtra(AlarmScheduler.EXTRA_DOSE_ID, 7L)
            .putExtra(AlarmScheduler.EXTRA_MED_NAME, "Med")
            .putExtra(AlarmScheduler.EXTRA_DOSAGE, "1")
            .putExtra(AlarmScheduler.EXTRA_TRIGGER_AT, now - 1_000)

        AlarmReceiver.recordFired(observer.context, intent)

        // At the moment forget() removes the registry entry, the ring is already durable:
        // a reboot in between finds it in the ringing store and rearmAll re-arms it.
        assertEquals(true, ringingHadDoseAtRemoval)
        // Final state, as before.
        assertTrue(DeviceStorage.prefs(context, BootReceiver.PREFS).contains("fired_at_7"))
        assertFalse(devicePrefs("dosekeeper_armed_alarms").contains("7"))
        assertEquals(listOf(7L), RingingDoseStore(context).restore(now).map { it.id })
    }

    /** Wraps the armed-alarms registry so a removal of dose 7 runs [onRemove] first. */
    private inner class RegistryRemovalObserver(private val onRemove: () -> Unit) {
        private val outer: Context = this@AlarmPathFixesTest.context
        private val device = outer.createDeviceProtectedStorageContext()
        private val real = device.getSharedPreferences("dosekeeper_armed_alarms", 0)
        private val observed = object : SharedPreferences by real {
            override fun edit(): SharedPreferences.Editor {
                val editor = real.edit()
                return object : SharedPreferences.Editor by editor {
                    override fun putString(key: String?, value: String?): SharedPreferences.Editor {
                        editor.putString(key, value)
                        return this
                    }
                    override fun remove(key: String?): SharedPreferences.Editor {
                        if (key == "7") onRemove()
                        editor.remove(key)
                        return this
                    }
                }
            }
        }
        val context: Context = object : ContextWrapper(outer) {
            override fun createDeviceProtectedStorageContext() = object : ContextWrapper(device) {
                override fun getSharedPreferences(name: String, mode: Int) =
                    if (name == "dosekeeper_armed_alarms") observed else super.getSharedPreferences(name, mode)
            }
        }
    }

    @Test fun aFailedAnswerSaveKeepsTheAlarmAndRepostsTheNotificationWithARetryNote() {
        val now = System.currentTimeMillis()
        DeviceStorage.migrated.add(BootReceiver.PREFS) // skip the move; the raw prefs get wrapped below
        assertTrue(AlarmScheduler.schedule(context, 7, now + 600_000, "Med", ""))
        // Post the notification as Dart's sync would (one missed dose: Taken/Skip buttons).
        OutstandingNotifier.show(context, "1 dose missed", "Med", now, doseId = 7L)
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        assertEquals(1, nm.activeNotifications.count { it.id == 4243 })

        val failing = FailingCommitContext().wrapped
        val intent = Intent(failing, OutstandingActionReceiver::class.java)
            .putExtra(AlarmScheduler.EXTRA_DOSE_ID, 7L)
            .putExtra(OutstandingNotifier.EXTRA_ACTION, OutstandingNotifier.ACTION_TAKEN)
        OutstandingActionReceiver().onReceive(failing, intent)

        // Nothing was saved: the alarm is still armed and no pending action was left...
        assertEquals(1, shadowOf(context.getSystemService(AlarmManager::class.java)).scheduledAlarms.size)
        assertFalse(DeviceStorage.prefs(context, BootReceiver.PREFS).contains("pending_action_7"))
        // ...and the notification is still up, now saying the save failed, buttons intact.
        val posted = nm.activeNotifications.first { it.id == 4243 }
        val text = posted.notification.extras.getString(Notification.EXTRA_TEXT)!!
        assertTrue(text.contains("Med"))
        assertTrue(text.contains("Couldn't save"))
        assertEquals(2, posted.notification.actions?.size ?: 0) // Taken + Skip, still retryable
    }

    @Test fun aFailedSaveOnANewerMultiDoseNotificationKeepsItButtonless() {
        val now = System.currentTimeMillis()
        DeviceStorage.migrated.add(BootReceiver.PREFS) // skip the move; the raw prefs get wrapped below
        // A newer multi-dose notification replaced the single-dose one the tap came from.
        OutstandingNotifier.show(context, "2 doses missed", "Med A, Med B", now, doseId = null)
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

        val failing = FailingCommitContext().wrapped
        val intent = Intent(failing, OutstandingActionReceiver::class.java)
            .putExtra(AlarmScheduler.EXTRA_DOSE_ID, 7L)
            .putExtra(OutstandingNotifier.EXTRA_ACTION, OutstandingNotifier.ACTION_TAKEN)
        OutstandingActionReceiver().onReceive(failing, intent)

        // The re-post keeps the multi-dose text and the failure note, but must NOT gain
        // dose-7 Taken/Skip buttons: multi-dose notifications have no answer buttons.
        val posted = nm.activeNotifications.first { it.id == 4243 }
        val text = posted.notification.extras.getString(Notification.EXTRA_TEXT)!!
        assertTrue(text.contains("Med A, Med B"))
        assertTrue(text.contains("Couldn't save"))
        assertTrue(text.contains("open the app"))
        assertEquals(0, posted.notification.actions?.size ?: 0)
        // A tap asks for Today: the app can still be open on another tab.
        val tap = shadowOf(posted.notification.contentIntent).savedIntent
        assertTrue(tap.getBooleanExtra(MainActivity.EXTRA_OPEN_TODAY, false))
    }

    /** A context whose device-protected [prefsName] always fail commit(). */
    private inner class FailingCommitContext(private val prefsName: String = BootReceiver.PREFS) {
        private val outer: Context = this@AlarmPathFixesTest.context
        private val device = outer.createDeviceProtectedStorageContext()
        private val real = device.getSharedPreferences(prefsName, 0)
        private val failing = object : SharedPreferences by real {
            override fun edit(): SharedPreferences.Editor {
                val editor = real.edit()
                return object : SharedPreferences.Editor by editor {
                    override fun putString(key: String?, value: String?): SharedPreferences.Editor {
                        editor.putString(key, value)
                        return this
                    }
                    override fun putLong(key: String?, value: Long): SharedPreferences.Editor {
                        editor.putLong(key, value)
                        return this
                    }
                    override fun remove(key: String?): SharedPreferences.Editor {
                        editor.remove(key)
                        return this
                    }
                    override fun commit(): Boolean {
                        // Like a failed disk write: the in-memory copy changes anyway.
                        editor.apply()
                        return false
                    }
                }
            }
        }
        val wrapped: Context = object : ContextWrapper(outer) {
            // RingingDoseStore works from context.applicationContext; without this the
            // wrapper would be bypassed and the real (working) prefs used.
            override fun getApplicationContext(): Context = this
            override fun createDeviceProtectedStorageContext() = object : ContextWrapper(device) {
                override fun getSharedPreferences(name: String, mode: Int) =
                    if (name == prefsName) failing else super.getSharedPreferences(name, mode)
            }
        }
    }

    @Test fun aFailedRingingStoreWriteKeepsTheRegistryEntryForRebootRecovery() {
        val now = System.currentTimeMillis()
        DeviceStorage.migrated.addAll(
            setOf(
                "dosekeeper_armed_alarms", BootReceiver.PREFS, "dosekeeper_answered_doses",
                "dosekeeper_settings", "dosekeeper_ringing_doses",
            ),
        ) // skip the move; the ringing-store prefs get wrapped below
        assertTrue(AlarmScheduler.schedule(context, 7, now + 60_000, "Med", "1"))
        val failing = FailingCommitContext("dosekeeper_ringing_doses").wrapped
        val intent = Intent(failing, AlarmReceiver::class.java)
            .putExtra(AlarmScheduler.EXTRA_DOSE_ID, 7L)
            .putExtra(AlarmScheduler.EXTRA_MED_NAME, "Med")
            .putExtra(AlarmScheduler.EXTRA_DOSAGE, "1")
            .putExtra(AlarmScheduler.EXTRA_TRIGGER_AT, now - 1_000)

        AlarmReceiver.recordFired(failing, intent)

        // The fired record still landed (its own prefs commit works)...
        assertTrue(DeviceStorage.prefs(context, BootReceiver.PREFS).contains("fired_at_7"))
        // ...but the registry entry STAYS: a reboot or package replace before a later
        // successful store write must still find the dose, so rearmAll can re-arm its
        // ring. (With a successful write the entry goes -- covered by
        // aFireIsRecordedInTheRingingStoreBeforeTheRegistryEntryGoes.)
        assertTrue(devicePrefs("dosekeeper_armed_alarms").contains("7"))
    }

    @Test fun aFailedAnswerMarkerClearingKeepsTheRegistryEntryToo() {
        val now = System.currentTimeMillis()
        DeviceStorage.migrated.addAll(
            setOf(
                "dosekeeper_armed_alarms", BootReceiver.PREFS, "dosekeeper_answered_doses",
                "dosekeeper_settings", "dosekeeper_ringing_doses",
            ),
        ) // skip the move; the answered prefs get wrapped below
        assertTrue(AlarmScheduler.schedule(context, 7, now + 60_000, "Med", "1"))
        // The ringing store writes fine; only clearing the answered marker fails.
        val failing = FailingCommitContext("dosekeeper_answered_doses").wrapped
        val intent = Intent(failing, AlarmReceiver::class.java)
            .putExtra(AlarmScheduler.EXTRA_DOSE_ID, 7L)
            .putExtra(AlarmScheduler.EXTRA_MED_NAME, "Med")
            .putExtra(AlarmScheduler.EXTRA_DOSAGE, "1")
            .putExtra(AlarmScheduler.EXTRA_TRIGGER_AT, now - 1_000)

        AlarmReceiver.recordFired(failing, intent)

        assertTrue(DeviceStorage.prefs(context, BootReceiver.PREFS).contains("fired_at_7"))
        // The store write succeeded, but dueAgain's removal did not commit: the stale
        // marker would still be on disk, so after a reboot it would reject the saved
        // ring -- the registry entry must stay.
        assertTrue(devicePrefs("dosekeeper_armed_alarms").contains("7"))
    }

    @Test fun aSecondFireWithStillFailingStoreWritesStillKeepsTheRegistryEntry() {
        val now = System.currentTimeMillis()
        DeviceStorage.migrated.addAll(
            setOf(
                "dosekeeper_armed_alarms", BootReceiver.PREFS, "dosekeeper_answered_doses",
                "dosekeeper_settings", "dosekeeper_ringing_doses",
            ),
        )
        assertTrue(AlarmScheduler.schedule(context, 7, now + 60_000, "Med", "1"))
        val failing = FailingCommitContext("dosekeeper_ringing_doses").wrapped
        val intent = Intent(failing, AlarmReceiver::class.java)
            .putExtra(AlarmScheduler.EXTRA_DOSE_ID, 7L)
            .putExtra(AlarmScheduler.EXTRA_MED_NAME, "Med")
            .putExtra(AlarmScheduler.EXTRA_DOSAGE, "1")
            .putExtra(AlarmScheduler.EXTRA_TRIGGER_AT, now - 1_000)

        AlarmReceiver.recordFired(failing, intent) // write fails; entry kept
        // A second fire (e.g. BOOT_COMPLETED re-armed the retained entry): the dose now
        // reads as already in the in-memory set -- that must NOT count as durable while
        // no commit ever succeeded. Retry fails again, entry still kept.
        AlarmReceiver.recordFired(failing, intent)

        assertTrue(devicePrefs("dosekeeper_armed_alarms").contains("7"))
    }
}
