package dev.susiee.dosekeeper

import android.app.AlarmManager
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.Build
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.util.ReflectionHelpers

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class AlarmServiceRestartTest {
    private lateinit var context: Context
    private lateinit var notifications: NotificationManager
    private val t = System.currentTimeMillis()

    @Before fun setUp() {
        context = RuntimeEnvironment.getApplication()
        notifications = context.getSystemService(NotificationManager::class.java)
        notifications.cancelAll()
        DeviceStorage.migrated.clear()
        RingingDoseStore(context).clear()
        DeviceStorage.prefs(context, BootReceiver.PREFS).edit().clear().commit()
        DeviceStorage.prefs(context, "dosekeeper_answered_doses").edit().clear().commit()
    }

    @After fun clearFallback() {
        // cancelAll clears Android's notifications but not the process cache.
        val posted = shadowOf(notifications).getNotification(4244) ?: return
        val ids = AlarmService.dosesFrom(posted.extras).map { it.id }.toLongArray()
        AlarmService.dropFallback(context, ids)
    }

    @Test fun newSnoozeExtendsExistingRingingEntryWithoutRegressingOnRedelivery() {
        val store = RingingDoseStore(context)
        val old = AlarmService.Due(101, "Earlier", "", t - 10_800_000, t - 1_800_000)
        val fresh = old.copy(snoozedUntil = t)
        store.add(old)
        assertEquals(true, store.readdDurable(fresh, t))
        assertEquals(listOf(fresh), store.readd(old, t))
        assertEquals(listOf(fresh), RingingDoseStore(context).restore(t + 6_000_000))
    }

    @Test fun queuedSnoozeCannotRestartAfterTheUserAnswersIt() {
        val intent = ringIntent(101, "Answered")
            .putExtra(AlarmScheduler.EXTRA_TRIGGER_AT, t - 600_000)
            .putExtra(AlarmScheduler.EXTRA_SNOOZED_UNTIL, t - 1_000)
        AlarmReceiver.recordFired(context, intent)
        AlarmScheduler.cancel(context, 101) // Today answers before service startup
        val service = Robolectric.buildService(AlarmService::class.java).create()
        try {
            assertEquals(Service.START_NOT_STICKY, service.get().onStartCommand(intent, 0, 1))
            assertEquals(false, AlarmService.isRinging(101))
            // Brought back after Android killed the app. From Android 12 on it can refuse to show the service then.
            shadowOf(service.get()).setThrowInStartForeground(IllegalStateException("not allowed"))
            assertEquals(Service.START_NOT_STICKY, service.get().onStartCommand(intent, Service.START_FLAG_REDELIVERY, 2))
        } finally {
            service.destroy()
        }
    }

    @Test fun alarmHasItsOwnGroupOnAndroid16WithAMissedDoseStillPosted() {
        OutstandingNotifier.show(context, "1 dose missed", "Earlier", t, doseId = 7)
        val service = Robolectric.buildService(AlarmService::class.java).create()
        // Java 17 runs Robolectric up to API 35. Exercise our builder's API check only.
        // The actual SystemUI decision needs an Android 16 emulator.
        val sdk = Build.VERSION.SDK_INT
        try {
            ReflectionHelpers.setStaticField(Build.VERSION::class.java, "SDK_INT", 36)
            service.get().onStartCommand(ringIntent(101, "Now"), 0, 1)
            val alarm = shadowOf(notifications).getNotification(AlarmService.NOTIFICATION_ID)
            val missed = shadowOf(notifications).getNotification(4243)
            assertEquals(2, missed.actions.size)
            assertNull(missed.group)
            assertNotNull(alarm.fullScreenIntent)
            assertNotNull(alarm.group)
        } finally {
            ReflectionHelpers.setStaticField(Build.VERSION::class.java, "SDK_INT", sdk)
            service.destroy()
        }
    }

    @Test fun restartWithOnlyLastIntentKeepsEveryDoseStillRinging() {
        val first = ringIntent(101, "First")
        val last = ringIntent(202, "Last")
        val firstProcess = Robolectric.buildService(AlarmService::class.java).create()
        firstProcess.get().onStartCommand(first, 0, 1)
        firstProcess.get().onStartCommand(last, 0, 2)

        // Destroying the service clears its process memory, as a process death does.
        // Android only redelivers the last start intent to START_REDELIVER_INTENT.
        firstProcess.destroy()
        val restartedProcess = Robolectric.buildService(AlarmService::class.java).create()
        restartedProcess.get().onStartCommand(last, Service.START_FLAG_REDELIVERY, 3)

        val notification = shadowOf(notifications)
            .getNotification(AlarmService.NOTIFICATION_ID)
        val fullScreenIntent = shadowOf(notification.fullScreenIntent).savedIntent
        assertEquals(
            listOf(101L, 202L),
            fullScreenIntent.getLongArrayExtra(AlarmService.EXTRA_DOSE_IDS)?.toList(),
        )
    }

    @Test fun restoreDropsOnlyDosesAnsweredAfterTheirRingStarted() {
        val store = RingingDoseStore(context)
        store.add(AlarmService.Due(101, "First", "", t))
        store.add(AlarmService.Due(202, "Last", "", t))
        DeviceStorage.prefs(context, BootReceiver.PREFS).edit()
            .putString("pending_action_101", "TAKEN")
            .putLong("pending_action_at_101", t + 1)
            .commit()

        assertEquals(listOf(202L), store.restore().map { it.id })
    }

    @Test fun aSnoozedDoseRingsAgainAtItsLaterTriggerTime() {
        val store = RingingDoseStore(context)
        store.add(AlarmService.Due(101, "First", "", t))
        DeviceStorage.prefs(context, BootReceiver.PREFS).edit()
            .putString("pending_action_101", "SNOOZE")
            .putLong("pending_action_at_101", t + 1)
            .commit()

        // The snooze action ended the old ring. Its next alarm has a later trigger time,
        // so the earlier action cannot hide that new ring from a service restart.
        store.add(AlarmService.Due(101, "First", "", t + 1_000))

        assertEquals(listOf(101L), store.restore().map { it.id })
    }

    @Test fun aSnoozedRingIsDroppedFromTheStoreUntilItsDeadline() {
        // The kill window in AlarmActivity.finishWith: the SNOOZE action committed with
        // its deadline, the answered-marker write did not. The old ring entry is still in
        // the store, but must stay off while the snooze is pending.
        val store = RingingDoseStore(context)
        store.add(AlarmService.Due(101, "First", "", t))
        val deadline = t + 600_000
        DeviceStorage.prefs(context, BootReceiver.PREFS).edit()
            .putString("pending_action_101", "SNOOZE")
            .putLong("pending_action_at_101", t + 1)
            .putLong("pending_action_snooze_until_101", deadline)
            .commit()

        assertEquals(emptyList<Long>(), store.restore(now = t + 2).map { it.id })
    }

    @Test fun aRedeliveredRingDuringASnoozeStaysOffUntilTheDeadline() {
        val store = RingingDoseStore(context)
        val deadline = t + 600_000
        DeviceStorage.prefs(context, BootReceiver.PREFS).edit()
            .putString("pending_action_101", "SNOOZE")
            .putLong("pending_action_at_101", t + 1)
            .putLong("pending_action_snooze_until_101", deadline)
            .commit()
        val dose = AlarmService.Due(101, "First", "", t)

        // The process died after the snooze committed: Android redelivers the old ring,
        // but it must not resume ringing before the snooze deadline.
        assertEquals(emptyList<Long>(), store.readd(dose, now = t + 2).map { it.id })
        // The snooze fires at its deadline: the ring comes back then, not hidden by the
        // stale SNOOZE record.
        assertEquals(listOf(101L), store.readd(dose, now = deadline + 1).map { it.id })
    }

    @Test fun aSnoozeRecordWithoutADeadlineNeverHidesARing() {
        // A SNOOZE record from before the deadline was saved with it (or a stale copy in
        // the credential prefs): it must not suppress a ring.
        val store = RingingDoseStore(context)
        store.add(AlarmService.Due(101, "First", "", t))
        DeviceStorage.prefs(context, BootReceiver.PREFS).edit()
            .putString("pending_action_101", "SNOOZE")
            .putLong("pending_action_at_101", t + 1)
            .commit()

        assertEquals(listOf(101L), store.restore(now = t + 2).map { it.id })
    }

    @Test fun restartRingsTheRedeliveredDoseEvenIfTheStoreLostIt() {
        val last = ringIntent(202, "Last")
        val firstProcess = Robolectric.buildService(AlarmService::class.java).create()
        firstProcess.get().onStartCommand(last, 0, 1)
        firstProcess.destroy()
        RingingDoseStore(context).clear() // a failed write or unreadable file

        val restartedProcess = Robolectric.buildService(AlarmService::class.java).create()
        restartedProcess.get().onStartCommand(last, Service.START_FLAG_REDELIVERY, 2)

        val notification = shadowOf(notifications).getNotification(AlarmService.NOTIFICATION_ID)
        assertEquals(
            listOf(202L),
            shadowOf(notification.fullScreenIntent).savedIntent
                .getLongArrayExtra(AlarmService.EXTRA_DOSE_IDS)?.toList(),
        )
    }

    @Test fun aRingLeftPastTheMissedGraceIsDropped() {
        // E.g. force-stopped mid-ring: its entry stays behind, and the next dose's alarm
        // screen must not list a dose from days ago.
        val store = RingingDoseStore(context)
        store.add(AlarmService.Due(101, "Old", "", t - AlarmScheduler.LATE_RING_WINDOW_MS - 1))
        store.add(AlarmService.Due(202, "New", "", t))

        assertEquals(listOf(202L), store.restore(now = t).map { it.id })
    }

    @Test fun aSnoozeRingingPastTheDosesGraceStaysInTheSet() {
        // 30-min snoozes: the 5th rings 2 h 30 min after the dose. Another dose firing or
        // a service restart re-reads the set, and must not drop it as missed mid-ring.
        val store = RingingDoseStore(context)
        val doseAt = t - AlarmScheduler.LATE_RING_WINDOW_MS - 30 * 60_000L
        store.add(AlarmService.Due(101, "Snoozed", "", doseAt, snoozedUntil = t))

        assertEquals(listOf(101L), store.restore(now = t + 1_000).map { it.id })
        assertEquals(
            emptyList<Long>(),
            store.restore(now = t + AlarmScheduler.LATE_RING_WINDOW_MS + 1).map { it.id },
        )
    }

    @Test fun fallbackKeepsALateSnoozeInTheStoreAndOnTheAlarmScreen() {
        val due = AlarmService.Due(303, "Fallback", "", t - AlarmScheduler.LATE_RING_WINDOW_MS - 1, t)
        val intent = ringIntent(due.id, due.name)
            .putExtra(AlarmScheduler.EXTRA_TRIGGER_AT, due.triggerAt)
            .putExtra(AlarmScheduler.EXTRA_SNOOZED_UNTIL, due.snoozedUntil)
        AlarmReceiver.recordFired(context, intent)
        AlarmService.notifyInstead(context, AlarmService.dueFrom(intent))

        assertEquals(listOf(due), RingingDoseStore(context).restore(t + 1_000))
        val notification = shadowOf(notifications).getNotification(4244)
        val screen = shadowOf(notification.fullScreenIntent).savedIntent
        assertEquals(listOf(due), AlarmService.dosesFrom(notification.extras))
        assertEquals(listOf(due), AlarmService.dosesFrom(screen.extras))
    }

    @Test fun aRebootKeepsOnlyARealSnoozesDeadline() {
        // A late arm (dose 90 min ago, ringing 10 s out) also has armedAt past the dose
        // time; it must not be re-armed as a "snooze", or the 2 h grace stretches.
        AlarmScheduler.schedule(context, 1, t + 10_000, "Late", "", ringStart = t - 90 * 60_000L)
        AlarmScheduler.schedule(context, 2, t + 600_000, "Snoozed", "", ringStart = t - 60_000, snoozedUntil = t + 600_000)
        val manager = context.getSystemService(AlarmManager::class.java)
        val alarms = shadowOf(manager)
        alarms.scheduledAlarms.forEach { manager.cancel(it.operation!!) }

        AlarmScheduler.rearmAll(context, t + 1_000)

        val snoozedUntil = alarms.scheduledAlarms.associate {
            val extras = shadowOf(it.operation).savedIntent
            extras.getLongExtra(AlarmScheduler.EXTRA_DOSE_ID, -1) to
                extras.getLongExtra(AlarmScheduler.EXTRA_SNOOZED_UNTIL, -1)
        }
        assertEquals(mapOf(1L to 0L, 2L to t + 600_000), snoozedUntil)
    }

    @Test fun aRebootMidRingRingsTheUnansweredDoseAgain() {
        // Both fired (so the reboot registry forgot them) and were ringing at the reboot.
        val ringingProcess = Robolectric.buildService(AlarmService::class.java).create()
        ringingProcess.get().onStartCommand(ringIntent(101, "Unanswered"), 0, 1)
        ringingProcess.get().onStartCommand(ringIntent(202, "Taken"), 0, 2)
        DeviceStorage.prefs(context, BootReceiver.PREFS).edit()
            .putString("pending_action_202", "TAKEN")
            .putLong("pending_action_at_202", System.currentTimeMillis() + 1)
            .commit()
        ringingProcess.destroy() // the reboot: no service, no alarms
        val manager = context.getSystemService(AlarmManager::class.java)
        val alarms = shadowOf(manager)
        alarms.scheduledAlarms.forEach { manager.cancel(it.operation!!) }

        val now = System.currentTimeMillis() + 2
        AlarmScheduler.rearmAll(context, now)

        val armed = ringAlarms(context)
        assertEquals(listOf(now + 10_000), armed.map { it.triggerAtTime })
        assertEquals(101L, armed.single().doseId)
    }

    @Test fun aRebootRingsADoseLeftOnTheFallbackNotificationAgain() {
        // Android 12 wouldn't start the service, so the dose only rang on the notification,
        // which the reboot clears. Its alarm fired, so the registry has nothing for it.
        AlarmService.notifyInstead(context, AlarmService.Due(303, "Fallback", "", t))
        AlarmService.notifyInstead(context, AlarmService.Due(404, "Answered", "", t))
        AlarmService.cancelFallback(context, 404) // e.g. marked taken on Today
        val alarms = shadowOf(context.getSystemService(AlarmManager::class.java))
        assertEquals(0, alarms.scheduledAlarms.size)

        val now = t + 1_000
        AlarmScheduler.rearmAll(context, now)

        val armed = ringAlarms(context)
        assertEquals(listOf(now + 10_000), armed.map { it.triggerAtTime })
        assertEquals(303L, armed.single().doseId)
    }

    @Test fun aRebootDoesNotRestartTheMissedGrace() {
        AlarmService.notifyInstead(context, AlarmService.Due(505, "Med", "", t)) // rang at t, never answered
        val manager = context.getSystemService(AlarmManager::class.java)
        val alarms = shadowOf(manager)
        AlarmScheduler.rearmAll(context, t + 1_000) // first reboot
        val fired = ringAlarms(context).single().intent
        assertEquals(t, fired.getLongExtra(AlarmScheduler.EXTRA_TRIGGER_AT, -1))

        // It rings again (AlarmReceiver hands its extras to the service), then another
        // reboot comes past 2 h after the first ring: it's missed now, not rung again.
        val service = Robolectric.buildService(AlarmService::class.java).create()
        service.get().onStartCommand(
            Intent(context, AlarmService::class.java).setAction(AlarmService.ACTION_RING).putExtras(fired), 0, 1,
        )
        service.destroy()
        alarms.scheduledAlarms.forEach { manager.cancel(it.operation!!) }
        AlarmScheduler.rearmAll(context, t + AlarmScheduler.LATE_RING_WINDOW_MS + 1)

        assertEquals(0, alarms.scheduledAlarms.size)
    }

    private fun ringIntent(id: Long, name: String) =
        Intent(context, AlarmService::class.java).apply {
            action = AlarmService.ACTION_RING
            putExtra(AlarmScheduler.EXTRA_DOSE_ID, id)
            putExtra(AlarmScheduler.EXTRA_MED_NAME, name)
            putExtra(AlarmScheduler.EXTRA_DOSAGE, "")
            putExtra(AlarmScheduler.EXTRA_TRIGGER_AT, System.currentTimeMillis())
        }
}
