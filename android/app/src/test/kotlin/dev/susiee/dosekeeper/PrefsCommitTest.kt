package dev.susiee.dosekeeper

import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.content.SharedPreferences
import android.provider.DocumentsContract
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.IOException

/**
 * Records the alarm path reads while Dart may not be running must commit, not
 * apply: a kill in apply()'s ~100 ms write window silently reverts them -- the
 * alarm screen would snooze for the old length, and a lost swipe would re-post
 * the missed-dose notification for doses the user already discarded. A failed
 * commit still changes the in-memory copy, so the old value is put back and
 * memory must match disk.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class PrefsCommitTest {
    private lateinit var context: Context

    @Before fun setUp() {
        context = RuntimeEnvironment.getApplication()
        // Skip the one-time credential->device migration: these tests read the
        // device-protected copy directly.
        DeviceStorage.migrated.clear()
        DeviceStorage.migrated.addAll(
            listOf(
                "dosekeeper_armed_alarms",
                BootReceiver.PREFS,
                "dosekeeper_answered_doses",
                "dosekeeper_settings",
                "dosekeeper_ringing_doses",
            ),
        )
    }

    private class Stats {
        var applied = 0
        var commits = 0
        var failCommits = false
    }

    private class CountingPrefs(private val real: SharedPreferences, private val stats: Stats) :
        SharedPreferences by real {
        override fun edit(): SharedPreferences.Editor {
            val editor = real.edit()
            return object : SharedPreferences.Editor by editor {
                override fun putString(key: String?, value: String?): SharedPreferences.Editor {
                    editor.putString(key, value)
                    return this
                }
                override fun putInt(key: String?, value: Int): SharedPreferences.Editor {
                    editor.putInt(key, value)
                    return this
                }
                override fun putLong(key: String?, value: Long): SharedPreferences.Editor {
                    editor.putLong(key, value)
                    return this
                }
                override fun putBoolean(key: String?, value: Boolean): SharedPreferences.Editor {
                    editor.putBoolean(key, value)
                    return this
                }
                override fun remove(key: String?): SharedPreferences.Editor {
                    editor.remove(key)
                    return this
                }
                override fun apply() {
                    stats.applied++
                    editor.apply()
                }
                override fun commit(): Boolean {
                    stats.commits++
                    // Like a failed disk write: the in-memory copy changes anyway.
                    if (stats.failCommits) {
                        editor.apply()
                        return false
                    }
                    return editor.commit()
                }
            }
        }
    }

    /** A context whose device-protected [file] counts apply vs commit and can fail commits. */
    private fun wrapped(file: String, stats: Stats): Context {
        val device = context.createDeviceProtectedStorageContext()
        val real = device.getSharedPreferences(file, Context.MODE_PRIVATE)
        return object : ContextWrapper(context) {
            override fun getApplicationContext(): Context = this
            override fun createDeviceProtectedStorageContext() =
                object : ContextWrapper(device) {
                    override fun getSharedPreferences(name: String, mode: Int): SharedPreferences =
                        if (name == file) CountingPrefs(real, stats)
                        else super.getSharedPreferences(name, mode)
                }
        }
    }

    @Test fun aFailedSnoozeLengthCommitKeepsTheStoredValueAndReportsRefusal() {
        val stats = Stats().apply { failCommits = true }
        val ctx = wrapped("dosekeeper_settings", stats)
        assertEquals(10, SnoozePrefs.snoozeMinutes(ctx))
        assertFalse("a refused write must be reported so the channel can error",
            SnoozePrefs.setSnoozeMinutes(ctx, 30))
        assertEquals("the alarm path commits, it does not apply", 1, stats.commits)
        assertEquals("a failed commit must not read as saved", 10, SnoozePrefs.snoozeMinutes(ctx))
    }

    @Test fun aFailedVolumeRampCommitKeepsTheStoredValueAndReportsRefusal() {
        val stats = Stats().apply { failCommits = true }
        val ctx = wrapped("dosekeeper_settings", stats)
        assertFalse(SnoozePrefs.volumeRamp(ctx))
        assertFalse(SnoozePrefs.setVolumeRamp(ctx, true))
        assertEquals(1, stats.commits)
        assertFalse(SnoozePrefs.volumeRamp(ctx))
    }

    @Test fun aSuccessfulSnoozeLengthWriteCommitsAndSticks() {
        val stats = Stats()
        val ctx = wrapped("dosekeeper_settings", stats)
        assertTrue(SnoozePrefs.setSnoozeMinutes(ctx, 30))
        assertEquals(1, stats.commits)
        assertEquals(30, SnoozePrefs.snoozeMinutes(ctx))
        // Re-saving the same value needs no write but still reports success.
        assertTrue(SnoozePrefs.setSnoozeMinutes(ctx, 30))
        assertEquals(1, stats.commits)
    }

    @Test fun aFailedDismissalCommitKeepsTheOldCutoff() {
        val stats = Stats().apply { failCommits = true }
        val ctx = wrapped(BootReceiver.PREFS, stats)
        OutstandingDismissedReceiver().onReceive(
            ctx,
            Intent().putExtra(OutstandingNotifier.KEY_DISMISSED_THROUGH, 123L),
        )
        assertEquals("the swipe must commit, not apply", 1, stats.commits)
        assertEquals(
            "a failed commit must not read as saved",
            0L,
            DeviceStorage.prefs(ctx, BootReceiver.PREFS)
                .getLong(OutstandingNotifier.KEY_DISMISSED_THROUGH, 0L),
        )
    }

    private fun countingBackupPrefs(real: SharedPreferences, stats: Stats) =
        object : ContextWrapper(context) {
            override fun getSharedPreferences(name: String, mode: Int) = CountingPrefs(real, stats)
        }

    /** A restore from that folder comes next, and only this says where to back up after it. */
    @Test fun aPickedFolderIsOnDiskOrThePickFails() {
        val stats = Stats()
        val real = context.getSharedPreferences("dosekeeper_backup", Context.MODE_PRIVATE)
        val ctx = countingBackupPrefs(real, stats)
        val picked = DocumentsContract.buildTreeDocumentUri("some.app", "Picked")
        assertEquals(mapOf("folderName" to "Picked"), BackupStore.setPendingFolder(ctx, picked))
        assertEquals("the pick must commit, not apply", 1, stats.commits)
        assertEquals(mapOf("pending_tree_uri" to "$picked"), real.all)

        stats.failCommits = true
        assertThrows(IOException::class.java) { BackupStore.setPendingFolder(ctx, picked) }
    }

    /** Dart forgets that a restored folder still has to be switched to once this returns. */
    @Test fun aFailedFolderSwitchThrowsAndCanBeTriedAgain() {
        val stats = Stats().apply { failCommits = true }
        val real = context.getSharedPreferences("dosekeeper_backup", Context.MODE_PRIVATE)
        val before = mapOf("tree_uri" to "content://old", "pending_tree_uri" to "content://picked")
        real.edit().apply { for ((key, uri) in before) putString(key, uri) }.commit()
        val ctx = countingBackupPrefs(real, stats)
        assertThrows(IOException::class.java) { BackupStore.confirmPendingFolder(ctx) }
        assertEquals("the switch must commit, not apply", 1, stats.commits)
        assertEquals("a failed commit must not read as saved", before, real.all)

        stats.failCommits = false
        BackupStore.confirmPendingFolder(ctx)
        assertEquals(mapOf("tree_uri" to "content://picked"), real.all)
    }
}
