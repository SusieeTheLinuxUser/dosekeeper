package dev.susiee.dosekeeper

import android.app.AlarmManager
import android.app.KeyguardManager
import android.content.Intent
import android.widget.Button
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class AlarmActivityTest {
    private fun lockScreen(context: android.content.Context) {
        // Locked, as when an alarm takes over the screen. (Robolectric also needs it: unlocked,
        // it calls the null keyguard callback.)
        shadowOf(context.getSystemService(KeyguardManager::class.java)).setKeyguardLocked(true)
    }

    @Test fun takenCancelsASnoozeAlreadyArmedForTheDose() {
        val context = RuntimeEnvironment.getApplication()
        DeviceStorage.migrated.clear()
        lockScreen(context)
        val now = System.currentTimeMillis()
        // Snooze was saved and armed, then the app died before the screen closed. Android
        // rebuilds the screen from its first intent, so it still offers Taken.
        AlarmScheduler.schedule(context, 7, now + 600_000, "Med", "")
        val intent = Intent(context, AlarmActivity::class.java)
            .putExtras(AlarmService.dosesBundle(listOf(AlarmService.Due(7, "Med", "", now))))
        val screen = Robolectric.buildActivity(AlarmActivity::class.java, intent).setup().get()

        screen.findViewById<Button>(R.id.alarm_taken).performClick()

        assertEquals(0, shadowOf(context.getSystemService(AlarmManager::class.java)).scheduledAlarms.size)
    }

    @Test fun aScreenRebuiltAfterItsOwnAnswerClosesInsteadOfReofferingTheDose() {
        val context = RuntimeEnvironment.getApplication()
        DeviceStorage.migrated.clear()
        lockScreen(context)
        val now = System.currentTimeMillis()
        AlarmScheduler.schedule(context, 7, now + 600_000, "Med", "")
        val intent = Intent(context, AlarmActivity::class.java)
            .putExtras(AlarmService.dosesBundle(listOf(AlarmService.Due(7, "Med", "", now))))
        val screen = Robolectric.buildActivity(AlarmActivity::class.java, intent).setup().get()

        screen.findViewById<Button>(R.id.alarm_taken).performClick()

        // The screen's own answer also marks the dose answered, not only pending_action_*.
        val answered = context.createDeviceProtectedStorageContext()
            .getSharedPreferences("dosekeeper_answered_doses", 0)
        assertTrue(answered.contains("7"))
        // A screen Android rebuilt from the same first intent (process killed after the
        // answer) lists nothing and closes, instead of letting Snooze re-arm the dose.
        val rebuilt = Robolectric.buildActivity(AlarmActivity::class.java, intent).setup().get()
        assertTrue(rebuilt.isFinishing)
    }

    @Test fun snoozeOnARebuiltScreenSkipsTheAnsweredDoseAndKeepsItsOriginalRingStart() {
        val context = RuntimeEnvironment.getApplication()
        DeviceStorage.migrated.clear()
        lockScreen(context)
        val now = System.currentTimeMillis()
        val ringStart = now - 60_000 // the doses came due a minute ago
        AlarmScheduler.schedule(context, 7, now + 60_000, "A", "")
        AlarmScheduler.schedule(context, 8, now + 60_000, "B", "")
        // Dose 7 was answered by this screen before a kill landed between the
        // pending_action commit and the answered-marker write: only the action record
        // is on disk.
        DeviceStorage.prefs(context, BootReceiver.PREFS).edit()
            .putString("pending_action_7", "TAKEN")
            .putLong("pending_action_at_7", now)
            .commit()
        val intent = Intent(context, AlarmActivity::class.java).putExtras(
            AlarmService.dosesBundle(
                listOf(
                    AlarmService.Due(7, "A", "", ringStart),
                    AlarmService.Due(8, "B", "", ringStart),
                ),
            ),
        )
        val screen = Robolectric.buildActivity(AlarmActivity::class.java, intent).setup().get()

        screen.findViewById<Button>(R.id.alarm_snooze).performClick()

        val fired = shadowOf(context.getSystemService(AlarmManager::class.java)).scheduledAlarms
            .map { it.triggerAtTime }.sorted()
        // Only dose 8 got a snooze alarm; dose 7's original alarm is untouched -- the
        // answered dose was not re-armed.
        assertEquals(2, fired.size)
        assertEquals(now + 60_000, fired[0])
        assertTrue(fired[1] >= now + 600_000 && fired[1] <= System.currentTimeMillis() + 600_000)
        // The snooze's registry entry keeps both times: the real ring start for the 2 h
        // late-ring window, and the snooze deadline to re-arm at after a reboot.
        val registry = context.createDeviceProtectedStorageContext()
            .getSharedPreferences("dosekeeper_armed_alarms", 0)
        val entry8 = JSONObject(registry.getString("8", null)!!)
        assertEquals(ringStart, entry8.getLong("triggerAt"))
        assertTrue(
            entry8.getLong("armedAt") >= now + 600_000 &&
                entry8.getLong("armedAt") <= System.currentTimeMillis() + 600_000,
        )
    }
}
