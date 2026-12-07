package dev.susiee.dosekeeper

import android.app.AlarmManager
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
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
}
