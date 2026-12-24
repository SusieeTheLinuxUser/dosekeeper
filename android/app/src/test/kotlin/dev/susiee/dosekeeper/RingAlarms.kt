package dev.susiee.dosekeeper

import android.app.AlarmManager
import android.content.Context
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.robolectric.Shadows.shadowOf
import org.robolectric.shadows.ShadowAlarmManager.ScheduledAlarm

/** Not the constant: under another name, the ones that an older version of the app has set could never be cancelled. */
private const val AGAIN = "dev.susiee.dosekeeper.ALARM_FIRE_AGAIN"
private const val LATER = 3 * 60_000L

/**
 * The alarms that are set, without the second one that each dose has 3 minutes later. No dose may lack it, and none
 * may be left over from another time.
 */
internal fun ringAlarms(context: Context): List<ScheduledAlarm> {
    val (second, rings) = secondAlarms(context) to allAlarms(context).filterNot { it.intent.action == AGAIN }
    val doses = rings.filter { it.intent.hasExtra(AlarmScheduler.EXTRA_DOSE_ID) } // not the daily sync
    assertEquals("one second alarm for each dose", doses.map { it.doseId }.distinct().sorted(), second.map { it.doseId }.sorted())
    assertTrue("3 minutes later", doses.map { it.doseId to it.triggerAtTime + LATER }.containsAll(second.map { it.doseId to it.triggerAtTime }))
    return rings
}

internal fun secondAlarms(context: Context) = allAlarms(context).filter { it.intent.action == AGAIN }

internal fun allAlarms(context: Context): List<ScheduledAlarm> =
    shadowOf(context.getSystemService(AlarmManager::class.java)).scheduledAlarms

internal val ScheduledAlarm.intent get() = shadowOf(operation).savedIntent
internal val ScheduledAlarm.doseId get() = intent.getLongExtra(AlarmScheduler.EXTRA_DOSE_ID, -1)
