package dev.susiee.dosekeeper

import android.app.AlarmManager
import android.app.KeyguardManager
import android.content.Intent
import android.widget.Button
import org.junit.Assert.assertEquals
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
    @Test fun takenCancelsASnoozeAlreadyArmedForTheDose() {
        val context = RuntimeEnvironment.getApplication()
        DeviceStorage.migrated.clear()
        // Locked, as when an alarm takes over the screen. (Robolectric also needs it: unlocked,
        // it calls the null keyguard callback.)
        shadowOf(context.getSystemService(KeyguardManager::class.java)).setKeyguardLocked(true)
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
}
