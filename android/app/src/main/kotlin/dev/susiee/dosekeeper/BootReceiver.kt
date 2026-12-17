package dev.susiee.dosekeeper

import android.app.AlarmManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.provider.Settings
import android.util.Log

/**
 * Alarms do not survive a reboot (or, on some OEM builds, an app update). This re-arms
 * them natively from AlarmScheduler's own record of what was armed -- without waiting
 * for the user to open the app, which used to be the only time Dart ran.
 *
 * Direct Boot: with a PIN set, nothing credential-encrypted is readable after a restart
 * until the first unlock, so a phone that restarts overnight and stays locked used to ring
 * nothing. LOCKED_BOOT_COMPLETED arrives before that unlock, and the registry lives in
 * device-protected storage (DeviceStorage), so the re-arm happens then. BOOT_COMPLETED
 * follows at unlock: it re-arms again (harmless, same alarms) and runs the Dart sync,
 * which can only run unlocked.
 *
 * Time/time-zone changes and the daily safety net arrive here too. Their alarms are
 * still armed (only the wall-clock meaning changed, or nothing changed), so they skip
 * the re-arm and only kick off a background Dart sync -- which re-materialises doses
 * on the new clock and tops the horizon up (see BackgroundSync).
 *
 * ColorOS only delivers these broadcasts to apps allowed to "auto-launch"; the user has
 * to allow that for DoseKeeper in the phone's settings (see README).
 */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        Log.i(TAG, "broadcast: ${intent.action}")
        when (intent.action) {
            Intent.ACTION_TIMEZONE_CHANGED,
            Intent.ACTION_TIME_CHANGED,
            BackgroundSync.ACTION_DAILY_SYNC,
            -> Unit // alarms are still armed; only Dart's picture needs refreshing

            // Android 12: revoking "Alarms & reminders" deletes the app's exact alarms, and
            // granting it again (in Settings, with the app closed) told nobody: they stayed
            // gone until some later sync. Re-arm them as exact from the registry now. Not a
            // boot, so the boot count stays: its warning is about auto-launch.
            AlarmManager.ACTION_SCHEDULE_EXACT_ALARM_PERMISSION_STATE_CHANGED,
            -> AlarmScheduler.rearmAll(context)

            Intent.ACTION_BOOT_COMPLETED,
            Intent.ACTION_LOCKED_BOOT_COMPLETED,
            Intent.ACTION_MY_PACKAGE_REPLACED,
            "android.intent.action.QUICKBOOT_POWERON",
            "com.htc.intent.action.QUICKBOOT_POWERON",
            -> {
                AlarmScheduler.rearmAll(context) // boot/replace: alarms are gone
                // Record that the boot re-arm actually ran. On OEM builds (ColorOS) a
                // sideloaded app gets these broadcasts only when "auto-launch" is allowed;
                // when it isn't, this never runs after a reboot and every alarm stays off
                // until the app is opened -- so Today compares the saved count against the
                // current BOOT_COUNT and warns. commit, not apply: a kill in apply's window
                // would leave the old count and a false warning (or a missed one).
                runCatching {
                    DeviceStorage.prefs(context, PREFS).edit()
                        .putLong(
                            KEY_BOOT_COUNT,
                            Settings.Global.getInt(
                                context.contentResolver,
                                Settings.Global.BOOT_COUNT,
                                0,
                            ).toLong(),
                        )
                        .commit()
                }.onFailure { Log.e(TAG, "couldn't save the boot count", it) }
            }

            // Exported, so any app can send this anything. Keep in step with the manifest.
            else -> return
        }
        BackgroundSync.armSafetyNet(context) // first: nothing below may fail before this
        BackgroundSync.request(context, goAsync())
    }

    companion object {
        private const val TAG = "DoseKeeper/Boot"
        const val PREFS = "dosekeeper_native"

        /** The BOOT_COUNT saved by the last boot re-arm that actually ran. */
        const val KEY_BOOT_COUNT = "boot_count"
    }
}
