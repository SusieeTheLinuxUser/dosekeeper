package dev.susiee.dosekeeper

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaPlayer
import android.media.RingtoneManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.VibrationAttributes
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.provider.Settings
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat

/**
 * Rings the alarm and keeps ringing until the user acknowledges it.
 *
 * Runs as a foreground service so the OS will not silently reclaim it mid-ring, plays
 * through the ALARM stream (so it is audible even on silent/vibrate), and posts a
 * full-screen-intent notification so the alarm UI takes over the screen even on lockscreen.
 */
class AlarmService : Service() {

    private var player: MediaPlayer? = null
    private var vibrator: Vibrator? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private var rampHandler: Handler? = null
    private val ringingStore by lazy { RingingDoseStore(this) }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val before = ringing.keys.toSet() // the store below already has a dose that starts ringing only now
        restoreRinging()
        when (intent?.action) {
            ACTION_RING -> {
                val due = dueFrom(intent)
                // A fresh snooze can be answered between receiver and service.
                // Like redelivery, recheck the store before starting the sound.
                if (flags and START_FLAG_REDELIVERY != 0 || due.snoozedUntil > 0L) {
                    ringing.clear()
                    ringingStore.readd(due).forEach { ringing[it.id] = it }
                    if (ringing.isEmpty()) {
                        Log.i(TAG, "dose ${due.id} was answered just before it rang, or is missed by now")
                        showQuietly()
                        stopSelf(startId)
                        return START_NOT_STICKY
                    }
                    resumeRinging()
                } else {
                    // Answered on Today since the receiver looked. Read now: ringing clears that mark.
                    val answered = AlarmScheduler.answeredOnItsWay(this, intent)
                    startRinging(due, again = due.id in before)
                    // Only now: Android crashes an app that ends this service without ever showing it.
                    if (answered) cancelFallback(this, due.id)
                }
            }
            ACTION_STOP -> {
                val handled = intent.getLongArrayExtra(EXTRA_DOSE_IDS)
                val remaining = if (handled == null) {
                    ringingStore.clear()
                    emptyList()
                } else {
                    ringingStore.remove(handled)
                }
                ringing.clear()
                remaining.forEach { ringing[it.id] = it }
                if (ringing.isEmpty()) { stopSelf(); return START_NOT_STICKY }
                // Another dose came due while the alarm screen was open: keep ringing for it.
                resumeRinging()
            }
            else -> if (ringing.isNotEmpty()) resumeRinging()
        }
        // START_REDELIVER_INTENT: if the process is killed mid-ring, come back ringing.
        return START_REDELIVER_INTENT
    }

    /**
     * [again]: this dose rings already. Its alarm can come twice: armed once more (a restart, a sync)
     * while Android was still delivering the first one. Then the sound goes on, it doesn't start over.
     */
    private fun startRinging(due: Due, again: Boolean) {
        // In doubt it does start over: a player that broke since is silent.
        val playing = again && runCatching { player?.isPlaying }.getOrNull() == true
        Log.i(TAG, if (playing) "dose ${due.id} rings already" else "ringing dose=${due.id} med=${due.name}")

        // Two doses due at the same instant each call this once. Both stay listed, so the
        // alarm screen shows both: it used to show only the latest, and the other dose
        // never got a screen of its own. Without releasing the previous ring's
        // player/vibrator/wakelock first, the old MediaPlayer would keep looping, orphaned.
        val active = ringingStore.add(due)
        ringing.clear()
        active.forEach { ringing[it.id] = it }
        refreshRinging(restartSound = !playing)
    }

    private fun restoreRinging() {
        ringing.clear()
        ringingStore.restore().forEach { ringing[it.id] = it }
    }

    /** Rebuilds the foreground notification after a service/process restart. */
    private fun resumeRinging() = refreshRinging(restartSound = player == null)

    private fun refreshRinging(restartSound: Boolean) {
        if (ringing.isEmpty()) return
        // Ringing means due, whatever was answered before (e.g. a ring Android brings back
        // after killing the app): a screen that hid it would leave this ring unstoppable.
        ringing.keys.forEach { AlarmActivity.dueAgain(this, it) }
        if (restartSound) releaseRingingResources()
        createChannel(this)
        startForeground(NOTIFICATION_ID, buildNotification(this, ringing.values.toList()))
        if (restartSound) {
            acquireWakeLock()
            playAlarmSound()
            startVibrating()
        }
        // The first alarm of a slow app can be refused this service, and rings as a notification (notifyInstead). The
        // second one gets here: one sound is enough. Without a player, the notification's is the only one.
        if (player != null) runCatching { dropFallback(this, ringing.keys.toLongArray()) }
    }

    /**
     * For a ring that was answered at the last moment, or is missed by now. Android crashes an app that ends this
     * service without ever showing it, so show it, with no sound and no alarm screen. It goes away with the service.
     */
    private fun showQuietly() {
        createChannel(this)
        val quiet = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_popup_reminder)
            .setContentTitle("Nothing left to ring")
            .setSilent(true) // the channel would let it pop up
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_DEFERRED) // Android 12+: gone before it shows
            .build()
        // Android 12+ can refuse it for a ring that it brings back after killing the app. Asking was enough then.
        runCatching { startForeground(QUIET_NOTIFICATION_ID, quiet) }.onFailure { Log.w(TAG, "couldn't show the service", it) }
    }

    private fun acquireWakeLock() {
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        @Suppress("DEPRECATION")
        wakeLock = pm.newWakeLock(
            PowerManager.FULL_WAKE_LOCK or PowerManager.ACQUIRE_CAUSES_WAKEUP,
            "DoseKeeper::AlarmWakeLock",
        ).apply { acquire(RING_TIMEOUT_MS) }
    }

    private fun playAlarmSound() {
        val chosen = RingtoneManager.getActualDefaultRingtoneUri(this, RingtoneManager.TYPE_ALARM)
        // Before the first unlock after a restart (Direct Boot) the chosen sound is a media
        // file that may not be readable yet. Settings' alarm URI plays the system's own copy,
        // kept in device storage for exactly this. So: that one first while locked, and
        // either one as the backup for the other -- a silent alarm is the worst outcome.
        val settingsCopy = Settings.System.DEFAULT_ALARM_ALERT_URI
        val uris = (if (DeviceStorage.isUnlocked(this)) listOf(chosen, settingsCopy) else listOf(settingsCopy, chosen))
            .plus(RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION)).filterNotNull().distinct()
        for (uri in uris) {
            try {
                // Assigned before it's set up, so a failure below (bad ringtone URI, prepare()
                // throwing) still leaves it where releaseRingingResources() will free it.
                player = MediaPlayer()
                player?.apply {
                    setDataSource(this@AlarmService, uri)
                    setAudioAttributes(
                        AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_ALARM)
                            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                            .build(),
                    )
                    isLooping = true
                    prepare()
                    // Quiet before start(), so not even the first moment plays at full volume.
                    val ramp = SnoozePrefs.volumeRamp(this@AlarmService)
                    if (ramp) setVolume(RAMP_START_VOLUME, RAMP_START_VOLUME)
                    start()
                    if (ramp) startVolumeRamp(this)
                }
                break
            } catch (e: Exception) {
                Log.e(TAG, "failed to play alarm sound $uri", e)
                // Only the player: the wake lock and vibration must keep going.
                player?.release()
                player = null
            }
        }
        if (player == null) return
        try {
            // Make sure the alarm stream is actually audible.
            val am = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            if (am.getStreamVolume(AudioManager.STREAM_ALARM) == 0) {
                am.setStreamVolume(
                    AudioManager.STREAM_ALARM,
                    (am.getStreamMaxVolume(AudioManager.STREAM_ALARM) * 0.7).toInt().coerceAtLeast(1),
                    0,
                )
            }
        } catch (e: Exception) {
            Log.e(TAG, "couldn't raise the alarm volume", e)
        }
    }

    /**
     * Opt-in ("Gradually louder alarm" on the Info page): step the volume up evenly from
     * RAMP_START_VOLUME to full over 30s, then leave it at full. For heavy sleepers a
     * flat blast doesn't wake. setVolume only scales this player against the alarm
     * stream's volume; the stream volume itself is never touched.
     */
    private fun startVolumeRamp(p: MediaPlayer) {
        val handler = Handler(Looper.getMainLooper()).also { rampHandler = it }
        var step = 0
        val tick = object : Runnable {
            override fun run() {
                // releaseRingingResources() cancels these callbacks; the identity check
                // covers any post that was already queued, so a released or replaced
                // player is never touched.
                if (player !== p) return
                step++
                if (step >= RAMP_STEPS) {
                    p.setVolume(1f, 1f)
                    rampHandler = null
                    return
                }
                val v = RAMP_START_VOLUME + (1f - RAMP_START_VOLUME) * step / RAMP_STEPS
                p.setVolume(v, v)
                handler.postDelayed(this, RAMP_STEP_MS)
            }
        }
        handler.postDelayed(tick, RAMP_STEP_MS)
    }

    private fun startVibrating() {
        vibrator = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            (getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as VibratorManager).defaultVibrator
        } else {
            @Suppress("DEPRECATION")
            getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
        }
        val pattern = longArrayOf(0, 800, 600)
        // Alarm usage, not the default UNKNOWN: Android drops UNKNOWN vibrations in
        // Battery Saver (only alarm/ringtone-class usages are allowlisted) and scales them
        // by the *media* vibration setting -- the low-battery overnight case is exactly when
        // the vibration matters.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            vibrator?.vibrate(
                VibrationEffect.createWaveform(pattern, 0),
                VibrationAttributes.Builder().setUsage(VibrationAttributes.USAGE_ALARM).build(),
            )
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            @Suppress("DEPRECATION")
            vibrator?.vibrate(
                VibrationEffect.createWaveform(pattern, 0),
                AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ALARM).build(),
            )
        } else {
            @Suppress("DEPRECATION")
            vibrator?.vibrate(pattern, 0)
        }
    }

    override fun onDestroy() {
        ringing.clear()
        releaseRingingResources()
        super.onDestroy()
    }

    private fun releaseRingingResources() {
        // Cancel the volume ramp first: its callbacks must never touch the player below
        // once it's released (this runs on a re-ring too, before the new player starts).
        rampHandler?.removeCallbacksAndMessages(null)
        rampHandler = null
        // stop() throws if the player never started (e.g. prepare() failed). release()
        // must still run, or the native player leaks for the life of the process.
        player?.let { p ->
            runCatching { p.stop() }
            p.release()
        }
        player = null
        vibrator?.cancel()
        wakeLock?.takeIf { it.isHeld }?.release()
    }

    data class Due(
        val id: Long,
        val name: String,
        val dosage: String,
        val triggerAt: Long = 0L,
        /**
         * A snooze's deadline, 0 if this ring isn't a snooze. A snooze keeps [triggerAt] at
         * the dose's own time (the 2 h grace counts from it), so without this a snooze
         * ringing over 2 h after the dose (5 x 30 min) read as missed and dropped out of
         * the ringing set mid-ring. Not set by a reboot re-arm: a reboot must not restart
         * the grace.
         */
        val snoozedUntil: Long = 0L,
    ) {
        val label get() = if (dosage.isBlank()) name else "$name - $dosage"
    }

    companion object {
        // The shared map is only a process cache. RingingDoseStore is the durable set used
        // when Android restarts this service with only its last delivered intent.
        private val ringing = LinkedHashMap<Long, Due>()
        const val EXTRA_DOSE_IDS = "dose_ids"
        const val EXTRA_MED_NAMES = "med_names"
        const val EXTRA_DOSAGES = "dosages"
        const val EXTRA_TRIGGER_ATS = "trigger_ats"
        private const val EXTRA_SNOOZE_DEADLINES = "snooze_deadlines"
        private const val TAG = "DoseKeeper/Service"
        const val ACTION_RING = "dev.susiee.dosekeeper.RING"
        const val ACTION_STOP = "dev.susiee.dosekeeper.STOP"
        const val CHANNEL_ID = "dose_alarms"
        private const val FALLBACK_CHANNEL_ID = "dose_alarms_fallback"
        const val NOTIFICATION_ID = 4242
        // Its own id, not the service's: stopping the service removes whatever sits under
        // NOTIFICATION_ID, which took a still-unanswered fallback dose with it.
        private const val FALLBACK_NOTIFICATION_ID = 4244
        // Its own too: a dose right behind it needs a new notification, or Android won't open its alarm screen.
        private const val QUIET_NOTIFICATION_ID = 4246
        private const val RING_TIMEOUT_MS = 5 * 60 * 1000L
        private const val RAMP_START_VOLUME = 0.1f
        private const val RAMP_STEPS = 30
        private const val RAMP_STEP_MS = 1000L
        const val EXTRA_RING_ON_OPEN = "ring_on_open"

        // The app-wide switch can block even a HIGH channel, including on Android
        // 12 where a notification may be the only thing making the alarm audible.
        internal fun notificationsEnabled(context: Context) =
            NotificationManagerCompat.from(context).areNotificationsEnabled()

        /**
         * True when the "Medication alarms" channel can't carry the full-screen intent:
         * full-screen intents launch only from a channel at IMPORTANCE_HIGH or higher, so
         * a channel the user (or an OEM) switched off OR lowered (LOW/DEFAULT) still lets
         * the audio ring but silently drops the lockscreen takeover. A channel that doesn't
         * exist yet can't be blocked (it is created on the first ring at HIGH).
         */
        fun isChannelBlocked(context: Context): Boolean {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return false
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val channel = nm.getNotificationChannel(CHANNEL_ID) ?: return false
            return channel.importance < NotificationManager.IMPORTANCE_HIGH
        }

        private fun createChannel(context: Context) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
            val channel = NotificationChannel(
                CHANNEL_ID,
                "Medication alarms",
                NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                description = "Rings when a dose is due. Do not disable."
                setSound(null, null) // the service plays the sound itself, on the alarm stream
                enableVibration(false)
                setBypassDnd(true)
                lockscreenVisibility = NotificationCompat.VISIBILITY_PUBLIC
            }
            (context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager)
                .createNotificationChannel(channel)
        }

        private fun buildNotification(
            context: Context,
            doses: List<Due>,
            ringOnOpen: Boolean = false,
            channel: String = CHANNEL_ID,
        ): Notification {
            val fullScreen = PendingIntent.getActivity(
                context,
                doses.last().id.toInt(),
                Intent(context, AlarmActivity::class.java).apply {
                    flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK
                    putExtras(dosesBundle(doses))
                    putExtra(EXTRA_RING_ON_OPEN, ringOnOpen)
                },
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )

            val title = doses.joinToString(", ") { it.label }
            return NotificationCompat.Builder(context, channel)
                .setSmallIcon(android.R.drawable.ic_popup_reminder)
                .setContentTitle("Time for $title")
                .setContentText("Tap to mark it taken")
                .setPriority(NotificationCompat.PRIORITY_MAX)
                .setCategory(NotificationCompat.CATEGORY_ALARM)
                // Android 16 can auto-group this with an existing missed-dose notice and mark
                // it SILENT before SystemUI sees it. Give the ring its own group at posting
                // time or SystemUI refuses the full-screen intent even on a locked phone.
                .setGroup(if (Build.VERSION.SDK_INT >= 36) channel else null)
                .setOngoing(true)
                .setAutoCancel(false)
                .setFullScreenIntent(fullScreen, true)
                .setContentIntent(fullScreen)
                .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
                // Android 12+ holds a foreground service's notification back 10 s, and with it the
                // full-screen alarm screen (seen on an Android 16 emulator: rang at :00, screen at :10).
                .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
                .build()
        }

        /** The dose an alarm/ring intent carries. Internal so AlarmReceiver records the same one. */
        internal fun dueFrom(intent: Intent) = Due(
            intent.getLongExtra(AlarmScheduler.EXTRA_DOSE_ID, -1L),
            intent.getStringExtra(AlarmScheduler.EXTRA_MED_NAME) ?: "Medication",
            intent.getStringExtra(AlarmScheduler.EXTRA_DOSAGE) ?: "",
            intent.getLongExtra(AlarmScheduler.EXTRA_TRIGGER_AT, System.currentTimeMillis()),
            intent.getLongExtra(AlarmScheduler.EXTRA_SNOOZED_UNTIL, 0L),
        )

        /** The doses as extras: the alarm screen's intent, and the fallback notification. */
        fun dosesBundle(doses: List<Due>) = Bundle().apply {
            putLongArray(EXTRA_DOSE_IDS, doses.map { it.id }.toLongArray())
            putStringArray(EXTRA_MED_NAMES, doses.map { it.name }.toTypedArray())
            putStringArray(EXTRA_DOSAGES, doses.map { it.dosage }.toTypedArray())
            putLongArray(EXTRA_TRIGGER_ATS, doses.map { it.triggerAt }.toLongArray())
            putLongArray(EXTRA_SNOOZE_DEADLINES, doses.map { it.snoozedUntil }.toLongArray())
        }

        fun dosesFrom(extras: Bundle?): List<Due> {
            val ids = extras?.getLongArray(EXTRA_DOSE_IDS) ?: return emptyList()
            val names = extras.getStringArray(EXTRA_MED_NAMES)
            val dosages = extras.getStringArray(EXTRA_DOSAGES)
            val triggerAts = extras.getLongArray(EXTRA_TRIGGER_ATS)
            val deadlines = extras.getLongArray(EXTRA_SNOOZE_DEADLINES)
            return ids.mapIndexed { i, id ->
                Due(
                    id,
                    names?.getOrNull(i) ?: "Medication",
                    dosages?.getOrNull(i) ?: "",
                    triggerAts?.getOrNull(i) ?: 0L,
                    deadlines?.getOrNull(i) ?: 0L,
                )
            }
        }

        /**
         * For when Android won't start this service: on Android 12 the inexact fallback alarm
         * (no "Alarms & reminders" access) gives no right to start one from the background.
         * Shows the alarm screen instead, which starts the ringing once it's open (allowed then).
         * Until then (unlocked phone: only a heads-up), the notification itself rings, on repeat.
         */
        fun notifyInstead(context: Context, due: Due) {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            // Two doses due together each land here. Keep the ones already listed: posting
            // just this one replaced them, and an earlier dose (its alarm already fired and
            // forgotten) then never showed or rang.
            val doses = fallbackDoses(nm).apply {
                removeAll { it.id == due.id }
                add(due)
            }
            postFallback(context, doses.toList())
            // A reboot clears the notification, and its alarm already fired, so only this
            // record brings the dose back (AlarmScheduler.rearmAll). Every answer path
            // already takes it off (stop, cancelFallback).
            RingingDoseStore(context).add(due)
        }

        private fun postFallback(context: Context, doses: List<Due>) {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) { // only Android 12 and 13 get here
                nm.createNotificationChannel(
                    NotificationChannel(FALLBACK_CHANNEL_ID, "Medication alarms (backup)", NotificationManager.IMPORTANCE_HIGH)
                        .apply {
                            description = "Rings when a dose is due and the normal alarm can't start. Do not disable."
                            setSound(
                                RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM),
                                AudioAttributes.Builder()
                                    .setUsage(AudioAttributes.USAGE_ALARM)
                                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                                    .build(),
                            )
                            enableVibration(true)
                            setBypassDnd(true)
                            lockscreenVisibility = NotificationCompat.VISIBILITY_PUBLIC
                        },
                )
            }
            val n = buildNotification(context, doses, ringOnOpen = true, channel = FALLBACK_CHANNEL_ID)
            n.extras.putAll(dosesBundle(doses)) // see fallbackDoses
            n.flags = n.flags or Notification.FLAG_INSISTENT // repeat the sound until it's dealt with
            // The alarm screen takes its doses off this once it has started them ringing.
            nm.notify(FALLBACK_NOTIFICATION_ID, n)
        }

        /**
         * The doses the fallback notification lists. Kept here, not only read back from the
         * notification: notify() is asynchronous, so a dose posted a moment ago (two doses
         * due together) may not be listed there yet. Read from the notification only when
         * this process hasn't posted one yet (it may have been restarted since).
         * Main thread only: receivers, the alarm screen and the method channel all run there.
         */
        private var fallback: MutableList<Due>? = null

        private fun fallbackDoses(nm: NotificationManager): MutableList<Due> =
            fallback ?: nm.activeNotifications.firstOrNull { it.id == FALLBACK_NOTIFICATION_ID }
                ?.let { dosesFrom(it.notification.extras) }.orEmpty().toMutableList()
                .also { fallback = it }

        /** True while this process's service rings for [doseId]. */
        internal fun isRinging(doseId: Long) = doseId in ringing

        /** The dose was dealt with elsewhere (Today, missed-dose notification): stop it ringing everywhere. */
        fun cancelFallback(context: Context, doseId: Long): Boolean {
            // Marked taken on Today while the service rings for it: without this it kept ringing.
            // The in-memory list, not the store: a store entry left by a killed ring doesn't
            // mean the service runs, and starting it from a background sync throws.
            val wasRinging = doseId in ringing
            val removed = RingingDoseStore(context).removeDurable(longArrayOf(doseId)).second
            if (wasRinging) {
                context.startService(Intent(context, AlarmService::class.java).apply {
                    action = ACTION_STOP
                    putExtra(EXTRA_DOSE_IDS, longArrayOf(doseId))
                })
            }
            dropFallback(context, longArrayOf(doseId))
            // And off an alarm screen that's still open for it, or Snooze there rings it again.
            return AlarmActivity.dropDoses(context, longArrayOf(doseId)) && removed
        }

        /**
         * Takes [doseIds] off the fallback notification: answered, or now ringing in the
         * service. One notification for every dose, so the rest stay on it, still ringing.
         */
        fun dropFallback(context: Context, doseIds: LongArray) {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val listed = fallbackDoses(nm)
            if (!listed.removeAll { it.id in doseIds }) return
            if (listed.isEmpty()) nm.cancel(FALLBACK_NOTIFICATION_ID) else postFallback(context, listed.toList())
        }

        /** [doseIds]: the doses the alarm screen dealt with; one that came due since keeps ringing. */
        fun stop(context: Context, doseIds: LongArray) {
            // Posted by notifyInstead when the service never started, so stopping it won't clear it.
            dropFallback(context, doseIds)
            RingingDoseStore(context).remove(doseIds) // the service reloads it on STOP
            context.startService(Intent(context, AlarmService::class.java).apply {
                action = ACTION_STOP
                putExtra(EXTRA_DOSE_IDS, doseIds)
            })
        }
    }
}
