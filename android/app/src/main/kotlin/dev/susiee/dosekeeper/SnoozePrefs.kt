package dev.susiee.dosekeeper

import android.content.Context
import android.util.Log

/**
 * The user's snooze length, in minutes. Stored natively (its own SharedPreferences file)
 * because the alarm screen snoozes while the Dart engine may not be running at all --
 * Dart only ever reads/writes it through the MethodChannel for the settings UI.
 *
 * Not in the JSON folder backup: that holds medications and dose history only. Google
 * backup (opt-in) does carry it, like every other preference, which is fine: a setting
 * following the user to a new phone is what they'd expect.
 */
object SnoozePrefs {
    private const val PREFS = "dosekeeper_settings"
    private const val KEY_SNOOZE_MINUTES = "snooze_minutes"
    private const val KEY_VOLUME_RAMP = "volume_ramp"

    val ALLOWED = setOf(5, 10, 15, 30)

    /** Missing/corrupt/unknown value falls back to 10, the historical hardcoded length. */
    fun snoozeMinutes(context: Context): Int {
        val v = prefs(context).getInt(KEY_SNOOZE_MINUTES, 10)
        return if (v in ALLOWED) v else 10
    }

    /**
     * True when the value is stored (or already was). False on a refused write
     * (full disk): the in-memory copy is rolled back, so the caller must report
     * the failure to Dart instead of letting the tap read as saved.
     */
    fun setSnoozeMinutes(context: Context, minutes: Int): Boolean {
        // Only the allowed choices are ever written, so the fallback above stays a fallback.
        if (minutes !in ALLOWED) return false
        val prefs = prefs(context)
        val before = prefs.getInt(KEY_SNOOZE_MINUTES, 10)
        if (before == minutes) return true // unchanged: nothing to persist
        // commit, not apply: the alarm screen reads this while Dart may not be running,
        // and a kill in apply()'s ~100 ms write window would silently revert the user's
        // choice for the next snooze. commit() still changes the in-memory copy when the
        // disk write fails, so put the old value back -- a retry must not read as saved.
        if (!prefs.edit().putInt(KEY_SNOOZE_MINUTES, minutes).commit()) {
            prefs.edit().putInt(KEY_SNOOZE_MINUTES, before).apply()
            Log.e(TAG, "couldn't persist the snooze length")
            return false
        }
        return true
    }

    /**
     * Whether the ring starts quiet and ramps to full volume. Default off: an alarm
     * must stay full volume unless the user explicitly chooses otherwise. Read by
     * AlarmService, which rings while Dart may not be running -- hence native, like
     * the snooze length.
     */
    fun volumeRamp(context: Context): Boolean =
        prefs(context).getBoolean(KEY_VOLUME_RAMP, false)

    /** Same contract as [setSnoozeMinutes]: false when the write was refused. */
    fun setVolumeRamp(context: Context, enabled: Boolean): Boolean {
        // AlarmService reads this while ringing with no Dart.
        val prefs = prefs(context)
        val before = prefs.getBoolean(KEY_VOLUME_RAMP, false)
        if (before == enabled) return true
        if (!prefs.edit().putBoolean(KEY_VOLUME_RAMP, enabled).commit()) {
            prefs.edit().putBoolean(KEY_VOLUME_RAMP, before).apply()
            Log.e(TAG, "couldn't persist the volume-ramp switch")
            return false
        }
        return true
    }

    private fun prefs(context: Context) =
        DeviceStorage.prefs(context, PREFS)

    private const val TAG = "DoseKeeper/Settings"
}
