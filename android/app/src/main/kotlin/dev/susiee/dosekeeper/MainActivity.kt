package dev.susiee.dosekeeper

import android.Manifest
import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import android.widget.Toast
import androidx.core.app.ActivityCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.Locale

/**
 * Bridges Dart (which owns the schedule and the database) to the native alarm layer
 * (which owns actually ringing on time).
 */
class MainActivity : FlutterActivity() {

    /** Waiting on a system picker (folder, file or save dialog); answered from onActivityResult. */
    private var pendingPick: MethodChannel.Result? = null

    /** The history export: what to write once the save dialog says where. */
    private var pendingCsv: ByteArray? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        BackgroundSync.armSafetyNet(this)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                // The calls a background sync can make (AlarmChannel) work with just a
                // context; only the rest below actually needs an activity.
                if (AlarmChannel.handle(this, call, result)) return@setMethodCallHandler
                when (call.method) {
                    "canScheduleExact" -> result.success(AlarmScheduler.canScheduleExact(this))

                    "openExactAlarmSettings" -> {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                            startActivity(
                                Intent(Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM)
                                    .setData(Uri.parse("package:$packageName")),
                            )
                        }
                        result.success(true)
                    }

                    "isIgnoringBatteryOptimizations" -> {
                        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
                        result.success(pm.isIgnoringBatteryOptimizations(packageName))
                    }

                    "requestIgnoreBatteryOptimizations" -> {
                        startActivity(
                            Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS)
                                .setData(Uri.parse("package:$packageName")),
                        )
                        result.success(true)
                    }

                    /**
                     * A phone that dies overnight can't ring, and nothing in the alarm pipeline
                     * can detect or survive that -- so warn while there's still time to plug in.
                     * Reads the sticky ACTION_BATTERY_CHANGED broadcast (passing a null receiver
                     * registers nothing; it just returns the last value), which needs no
                     * permission. Anything plugged in counts as fine even if the level is low:
                     * "plugged but not charging" (e.g. a weak USB port) still isn't the
                     * die-overnight case this is for.
                     */
                    "isBatteryLow" -> {
                        val status = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
                        val level = status?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1
                        val scale = status?.getIntExtra(BatteryManager.EXTRA_SCALE, -1) ?: -1
                        val plugged = status?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: 0
                        // Unknown level -> don't cry wolf; a warning that's wrong trains the
                        // user to ignore the real ones above it.
                        val low = level >= 0 && scale > 0 &&
                            level * 100 / scale <= LOW_BATTERY_PERCENT && plugged == 0
                        result.success(low)
                    }

                    /**
                     * No single "fix" dialog exists for a low battery, so open the closest
                     * settings screen. Battery-saver settings isn't guaranteed to resolve on
                     * every OEM build (ColorOS reshuffles settings), hence the fallback.
                     */
                    "openBatterySettings" -> {
                        try {
                            startActivity(Intent(Settings.ACTION_BATTERY_SAVER_SETTINGS))
                        } catch (e: ActivityNotFoundException) {
                            startActivity(Intent(Settings.ACTION_SETTINGS))
                        }
                        result.success(true)
                    }

                    /**
                     * True when a reboot happened whose boot re-arm never ran: BootReceiver saves
                     * BOOT_COUNT every time it re-arms, and on OEM builds (ColorOS) it only gets
                     * the boot broadcasts when "auto-launch" is allowed -- otherwise every alarm
                     * stays off until the app is opened. A saved count behind the current one
                     * means exactly that, so Today warns and offers the app details page, where
                     * auto-launch is switched on. Never saved (fresh install, or a build from
                     * before this check): the app is running now, so this boot's alarms are
                     * armed -- save the current count as the baseline and read as fine. Without
                     * the baseline a phone whose boot broadcasts never arrive would never warn.
                     */
                    "bootRearmStale" -> {
                        val prefs = DeviceStorage.prefs(this, BootReceiver.PREFS)
                        val saved = prefs.getLong(BootReceiver.KEY_BOOT_COUNT, Long.MIN_VALUE)
                        val current = Settings.Global.getInt(
                            contentResolver,
                            Settings.Global.BOOT_COUNT,
                            0,
                        ).toLong()
                        if (saved == Long.MIN_VALUE) {
                            prefs.edit().putLong(BootReceiver.KEY_BOOT_COUNT, current).commit()
                        }
                        result.success(saved != Long.MIN_VALUE && saved < current)
                    }

                    "openAppDetails" -> {
                        startActivity(
                            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
                                .setData(Uri.parse("package:$packageName")),
                        )
                        result.success(true)
                    }

                    /**
                     * Android 14+ made full-screen intents a special access the user (or the
                     * OS, after a reinstall) can switch off. Then the alarm rings but never
                     * takes over the lockscreen -- same silent failure as notifications off.
                     */
                    "canUseFullScreenIntent" -> result.success(
                        Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE ||
                            (getSystemService(Context.NOTIFICATION_SERVICE) as android.app.NotificationManager)
                                .canUseFullScreenIntent(),
                    )

                    "openFullScreenIntentSettings" -> {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                            val pkg = Uri.parse("package:$packageName")
                            try {
                                startActivity(Intent(Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT).setData(pkg))
                            } catch (e: ActivityNotFoundException) {
                                // OEM builds may drop that screen; the app's own page still has the switch.
                                startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).setData(pkg))
                            }
                        }
                        result.success(true)
                    }

                    /**
                     * The "Medication alarms" channel itself can be switched off per channel
                     * (or demoted by an OEM): the ringing foreground-service notification --
                     * and with it the full-screen intent that takes over the lockscreen -- is
                     * then silently dropped, while the audio still rings. Same silent-failure
                     * class as the two above, so the Today screen warns on it. A channel that
                     * doesn't exist yet can't be blocked (created on first ring, allowed).
                     */
                    "isAlarmChannelBlocked" -> result.success(AlarmService.isChannelBlocked(this))

                    "openAlarmChannelSettings" -> {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            try {
                                startActivity(
                                    Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS).apply {
                                        putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                                        putExtra(Settings.EXTRA_CHANNEL_ID, AlarmService.CHANNEL_ID)
                                    },
                                )
                            } catch (e: ActivityNotFoundException) {
                                // OEM builds may drop that screen; the app's notification page still lists the channel.
                                startActivity(
                                    Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                                        putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                                    },
                                )
                            }
                        }
                        result.success(true)
                    }

                    "hasNotificationPermission" -> result.success(AlarmService.notificationsEnabled(this))

                    "requestNotificationPermission" -> {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            ActivityCompat.requestPermissions(
                                this,
                                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                                0,
                            )
                        } else {
                            // No runtime prompt before Android 13. Only Settings can
                            // undo an app-wide block.
                            val details = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
                                .setData(Uri.parse("package:$packageName"))
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                                try {
                                    startActivity(
                                        Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                                            .putExtra(Settings.EXTRA_APP_PACKAGE, packageName),
                                    )
                                } catch (_: ActivityNotFoundException) {
                                    startActivity(details)
                                }
                            } else {
                                startActivity(details)
                            }
                        }
                        result.success(true)
                    }

                    "appVersion" -> {
                        result.success(packageManager.getPackageInfo(packageName, 0).versionName)
                    }

                    /** The snooze length in minutes; native, so it works while Dart isn't running. */
                    "getSnoozeMinutes" -> result.success(SnoozePrefs.snoozeMinutes(this))

                    "setSnoozeMinutes" -> {
                        val minutes = (call.argument<Number>("minutes") ?: 10).toInt()
                        // A refused commit (e.g. full disk) must reach Dart as a channel
                        // error, so the settings UI toasts "couldn't save" instead of
                        // silently keeping the old value.
                        if (SnoozePrefs.setSnoozeMinutes(this, minutes)) {
                            result.success(SnoozePrefs.snoozeMinutes(this))
                        } else {
                            result.error("save_failed", "Could not save the snooze length", null)
                        }
                    }

                    /** The volume-ramp switch; native, so AlarmService can ring without Dart. */
                    "getVolumeRamp" -> result.success(SnoozePrefs.volumeRamp(this))

                    "setVolumeRamp" -> {
                        val enabled = call.argument<Boolean>("enabled") == true
                        if (SnoozePrefs.setVolumeRamp(this, enabled)) {
                            result.success(SnoozePrefs.volumeRamp(this))
                        } else {
                            result.error("save_failed", "Could not save the setting", null)
                        }
                    }

                    "openUrl" -> {
                        try {
                            startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(call.argument<String>("url"))))
                            result.success(true)
                        } catch (e: ActivityNotFoundException) {
                            result.success(false)
                        }
                    }

                    // --- backups (see BackupStore for why a user-picked folder) ---

                    "backupStatus" -> io(result) { BackupStore.status(this) }

                    "googleBackupEnabled" -> result.success(BackupStore.googleBackupEnabled(this))

                    "setGoogleBackupEnabled" -> {
                        BackupStore.setGoogleBackupEnabled(this, call.argument<Boolean>("enabled") == true)
                        result.success(true)
                    }

                    "pickBackupFolder" -> startPicker(
                        result,
                        Intent(Intent.ACTION_OPEN_DOCUMENT_TREE),
                        REQ_PICK_BACKUP_FOLDER,
                    )

                    "listBackups" -> io(result) {
                        BackupStore.list(this, pending = call.argument<Boolean>("pending") == true)
                    }

                    "readBackup" -> io(result) {
                        BackupStore.read(
                            this,
                            call.argument<String>("name")!!,
                            pending = call.argument<Boolean>("pending") == true,
                        )
                    }

                    /** The user answered "keep" or restored: the pending folder becomes active. */
                    "confirmBackupFolder" -> io(result) {
                        BackupStore.confirmPendingFolder(this)
                        true
                    }

                    /** Any other exit from the folder pick: the pending folder goes away. */
                    "discardBackupFolder" -> io(result) {
                        BackupStore.discardPendingFolder(this)
                        true
                    }

                    "writeBackup" -> io(result) {
                        BackupStore.write(
                            this,
                            call.argument<String>("name")!!,
                            call.argument<String>("content")!!,
                        )
                        true
                    }

                    "deleteBackup" -> io(result) {
                        BackupStore.delete(this, call.argument<String>("name")!!)
                        true
                    }

                    /** Any file, not just *.json: many file managers label JSON as octet-stream. */
                    "pickBackupFile" -> startPicker(
                        result,
                        Intent(Intent.ACTION_OPEN_DOCUMENT)
                            .addCategory(Intent.CATEGORY_OPENABLE)
                            .setType("*/*"),
                        REQ_PICK_BACKUP_FILE,
                    )

                    "csvSeparator" -> result.success(BackupStore.csvSeparator(Locale.getDefault()))

                    "saveCsv" -> saveCsv(
                        call.argument<String>("name")!!,
                        call.argument<ByteArray>("bytes")!!,
                        result,
                    )

                    /** Fire a test alarm N seconds out, to prove the pipeline end to end. */
                    "testAlarm" -> {
                        val seconds = (call.argument<Number>("seconds") ?: 10).toLong()
                        AlarmScheduler.schedule(
                            context = this,
                            doseId = 999_999L,
                            triggerAtMillis = System.currentTimeMillis() + seconds * 1000,
                            medName = call.argument<String>("medName") ?: "Test alarm",
                            dosage = call.argument<String>("dosage") ?: "",
                        )
                        result.success(true)
                    }

                    else -> result.notImplemented()
                }
            }
    }

    /**
     * Back leaves the app in the background, like Home does. Closing it would stop Dart in the
     * middle of the sync after a change: a medication resumed just before had no alarm, while the
     * widget said all was done.
     */
    override fun popSystemNavigator(): Boolean = moveTaskToBack(true)

    /** The widget or the missed-dose notification was tapped while the app was already open. */
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        if (intent.getBooleanExtra(EXTRA_OPEN_TODAY, false)) {
            flutterEngine?.let {
                MethodChannel(it.dartExecutor.binaryMessenger, CHANNEL).invokeMethod("openToday", null)
            }
        }
    }

    private fun startPicker(result: MethodChannel.Result, intent: Intent, requestCode: Int) {
        // A second tap while a picker is open: answer the first so it never hangs.
        pendingPick?.success(null)
        pendingPick = result
        try {
            startActivityForResult(intent, requestCode)
        } catch (e: ActivityNotFoundException) {
            pendingPick = null
            result.error("no_picker", "This phone has no file picker for that", null)
        }
    }

    /** Android's own save dialog: it needs no storage permission. */
    internal fun saveCsv(name: String, bytes: ByteArray, result: MethodChannel.Result) {
        pendingCsv = bytes
        startPicker(
            result,
            Intent(Intent.ACTION_CREATE_DOCUMENT)
                .addCategory(Intent.CATEGORY_OPENABLE)
                // Android's own name for a .csv file. With "text/csv" the dialog refuses to replace
                // an older export, and Android 7 to 9 leaves ".csv" off the end of a second one.
                .setType("text/comma-separated-values")
                .putExtra(Intent.EXTRA_TITLE, name),
            REQ_SAVE_CSV,
        )
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode !in REQ_PICK_BACKUP_FOLDER..REQ_SAVE_CSV) return
        val uri = data?.data?.takeIf { resultCode == Activity.RESULT_OK }
        val result = pendingPick
        if (result == null) {
            if (requestCode == REQ_SAVE_CSV && uri != null) dropLostCsv(uri)
            return
        }
        pendingPick = null
        if (uri == null) {
            result.success(null) // cancelled
            return
        }
        when (requestCode) {
            // Pending, not active: Dart still has to ask "restore or keep?" and only a
            // confirmBackupFolder makes this the backup folder (see BackupStore).
            REQ_PICK_BACKUP_FOLDER -> io(result) { BackupStore.setPendingFolder(this, uri) }
            REQ_PICK_BACKUP_FILE -> io(result) { BackupStore.readUri(this, uri) }
            REQ_SAVE_CSV -> {
                val bytes = pendingCsv // read here, before a next export can replace it
                io(result) {
                    BackupStore.saveCsv(this, uri, bytes!!)
                    true
                }
            }
        }
    }

    /**
     * Android closed the app behind the save dialog, and the history to write went with it. The
     * dialog has made the file by then: empty, but it could pass for the export.
     */
    private fun dropLostCsv(doc: Uri) {
        Thread {
            runCatching { BackupStore.deleteIfEmpty(this, doc) }
            runOnUiThread {
                Toast.makeText(this, "The file wasn't saved. Please export again.", Toast.LENGTH_LONG).show()
            }
        }.start()
    }

    /**
     * Runs file I/O off the main thread (a slow provider must not freeze the UI) and
     * reports back on it, where MethodChannel results have to be delivered. Failures
     * go to Dart as errors, never swallowed: a backup that silently didn't happen is
     * the one failure this feature can't afford.
     */
    private fun io(result: MethodChannel.Result, work: () -> Any?) {
        val main = Handler(Looper.getMainLooper())
        Thread {
            try {
                val value = work()
                main.post { result.success(value) }
            } catch (e: Exception) {
                main.post { result.error("backup_io", e.message ?: e.javaClass.simpleName, null) }
            }
        }.start()
    }

    companion object {
        private const val CHANNEL = "dev.susiee.dosekeeper/alarms"
        const val EXTRA_OPEN_TODAY = "openToday"
        private const val REQ_PICK_BACKUP_FOLDER = 4201
        private const val REQ_PICK_BACKUP_FILE = 4202
        private const val REQ_SAVE_CSV = 4203

        /** At or below this (and unplugged), the Today screen warns to charge. */
        private const val LOW_BATTERY_PERCENT = 20
    }
}
