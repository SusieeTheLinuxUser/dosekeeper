package dev.susiee.dosekeeper

import android.app.Activity
import android.content.ContentProvider
import android.content.ContentValues
import android.content.Intent
import android.database.Cursor
import android.net.Uri
import android.os.Bundle
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.system.ErrnoException
import android.system.OsConstants
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileDescriptor
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.shadows.ShadowActivity
import org.robolectric.shadows.ShadowLinux
import org.robolectric.shadows.ShadowToast

/** The history export: what the save dialog is asked for, and what is in the file afterwards. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], shadows = [SaveCsvTest.Disk::class])
class SaveCsvTest {
    /** The storage app behind the save dialog, with one real file. */
    class Storage : ContentProvider() {
        override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor =
            if (mode == "r") {
                ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
            } else {
                // Doesn't empty the file first, like "w" since Android 10.
                ParcelFileDescriptor.open(writesTo, ParcelFileDescriptor.MODE_WRITE_ONLY)
            }

        override fun call(method: String, arg: String?, extras: Bundle?): Bundle? {
            if (method == "android:deleteDocument") file.delete()
            return null
        }

        override fun onCreate() = true
        override fun query(u: Uri, p: Array<String>?, s: String?, a: Array<String>?, o: String?): Cursor? = null
        override fun getType(uri: Uri): String? = null
        override fun insert(uri: Uri, values: ContentValues?): Uri? = null
        override fun delete(uri: Uri, s: String?, a: Array<String>?) = 0
        override fun update(uri: Uri, values: ContentValues?, s: String?, a: Array<String>?) = 0
    }

    /** Says what came of the write once the app waits for the disk. */
    @Implements(className = "libcore.io.Linux", isInAndroidSdk = false)
    class Disk : ShadowLinux() {
        @Implementation
        fun fsync(fd: FileDescriptor) {
            if (syncError != 0) throw ErrnoException("fsync", syncError)
        }
    }

    private companion object {
        lateinit var file: File
        lateinit var writesTo: File
        var syncError = 0
    }

    private val csv = "\uFEFFDate;Medication\r\n2026-12-21;Żółć\r\n".toByteArray()
    private lateinit var dialog: ShadowActivity.IntentForResult

    @Before fun setUp() {
        file = File.createTempFile("history", ".csv") // empty, as the save dialog leaves it
        writesTo = file
        syncError = 0
        Robolectric.setupContentProvider(Storage::class.java, "storage")
    }

    private fun newScreen() = Robolectric.buildActivity(MainActivity::class.java).get()

    private fun answerDialog(screen: MainActivity, resultCode: Int) = shadowOf(screen).receiveResult(
        dialog.intent,
        resultCode,
        Intent().setData(Uri.parse("content://storage/document/history")),
    )

    private fun waitFor(done: () -> Boolean) {
        repeat(1000) {
            shadowOf(Looper.getMainLooper()).idle()
            if (done()) return
            Thread.sleep(5)
        }
        throw AssertionError("timed out")
    }

    /** Exports, answers the save dialog, and returns what Dart is told. */
    private fun export(resultCode: Int = Activity.RESULT_OK): Any? {
        val told = mutableListOf<Any?>()
        val screen = newScreen()
        screen.saveCsv("dosekeeper-history-2026-12-23.csv", csv, object : MethodChannel.Result {
            override fun success(result: Any?) { told.add(result) }
            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) { told.add("error") }
            override fun notImplemented() = Unit
        })
        dialog = shadowOf(screen).nextStartedActivityForResult
        answerDialog(screen, resultCode)
        waitFor { told.isNotEmpty() }
        return told.single()
    }

    /** Android closes the app while the save dialog is open: a new screen gets the answer. */
    private fun exportWithRestart() {
        export(Activity.RESULT_CANCELED)
        val screen = newScreen()
        screen.startActivityForResult(dialog.intent, dialog.requestCode)
        answerDialog(screen, Activity.RESULT_OK)
        waitFor { ShadowToast.getTextOfLatestToast() != null }
    }

    @Test fun theBytesEndUpUnchangedInTheFileTheUserPicks() {
        assertEquals(true, export())

        assertArrayEquals(csv, file.readBytes())
        assertEquals(Intent.ACTION_CREATE_DOCUMENT, dialog.intent.action)
        assertTrue(dialog.intent.hasCategory(Intent.CATEGORY_OPENABLE))
        assertEquals("text/comma-separated-values", dialog.intent.type)
        assertEquals("dosekeeper-history-2026-12-23.csv", dialog.intent.getStringExtra(Intent.EXTRA_TITLE))
    }

    @Test fun replacingALongerFileLeavesNothingOfIt() {
        file.writeText("an older export\r\n".repeat(100))
        assertEquals(true, export())
        assertArrayEquals(csv, file.readBytes())
    }

    @Test fun backingOutOfTheDialogWritesNothing() {
        file.writeText("older")
        assertNull(export(Activity.RESULT_CANCELED))
        assertEquals("older", file.readText())
    }

    @Test fun aFullDiskIsAnErrorAndLeavesNoHalfFile() {
        writesTo = File("/dev/full")
        assertEquals("error", export())
        assertFalse(file.exists())
    }

    @Test fun aFullDiskThatOnlyShowsAtTheEndIsAnErrorToo() {
        syncError = OsConstants.ENOSPC
        assertEquals("error", export())
        assertFalse(file.exists())
    }

    @Test fun aStorageAppThatIsGoneIsAnErrorAndTheOlderFileStays() {
        file.writeText("older")
        writesTo = File("/gone/history.csv")
        assertEquals("error", export())
        assertEquals("older", file.readText())
    }

    @Test fun aStreamThatCannotBeSyncedIsNoError() {
        syncError = OsConstants.EINVAL
        assertEquals(true, export())
    }

    @Test fun aRestartBehindTheDialogLeavesNoEmptyFile() {
        exportWithRestart()
        assertFalse(file.exists())
    }

    @Test fun aRestartBehindTheDialogKeepsAnOlderFile() {
        file.writeText("older")
        exportWithRestart()
        assertEquals("older", file.readText())
    }
}
