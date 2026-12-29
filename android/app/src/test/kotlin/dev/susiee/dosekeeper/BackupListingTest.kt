package dev.susiee.dosekeeper

import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.Bundle
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import java.io.File
import java.io.IOException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/** Only a complete, empty listing lets the picker start writing without asking first. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class BackupListingTest {
    class Storage : ContentProvider() {
        var listing: Cursor? = null
        var refreshing: (() -> Cursor)? = null
        lateinit var today: File
        lateinit var temp: File
        var deleted = false

        override fun onCreate() = true
        override fun query(u: Uri, p: Array<String>?, s: String?, a: Array<String>?, o: String?) =
            if (u.lastPathSegment == "children") refreshing?.invoke() ?: listing else null

        private fun expectDocument(uri: Uri, id: String) {
            assertEquals("storage", uri.authority)
            assertEquals(id, DocumentsContract.getDocumentId(uri))
        }

        override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
            expectDocument(uri, if (mode == "r") "1" else "tmp")
            return if (mode == "r") ParcelFileDescriptor.open(today, ParcelFileDescriptor.MODE_READ_ONLY)
            else ParcelFileDescriptor.open(temp, ParcelFileDescriptor.MODE_WRITE_ONLY)
        }

        override fun call(method: String, arg: String?, extras: Bundle?): Bundle? {
            val reply = Bundle()
            when (method) {
                "android:createDocument" -> {
                    expectDocument(extras?.getParcelable("uri", Uri::class.java)!!, "Backups")
                    reply.putParcelable("uri", Uri.parse("content://storage/document/tmp"))
                }
                "android:deleteDocument" -> {
                    expectDocument(extras?.getParcelable("uri", Uri::class.java)!!, "1")
                    deleted = today.delete()
                }
                "android:renameDocument" -> {
                    expectDocument(extras?.getParcelable("uri", Uri::class.java)!!, "tmp")
                    check(temp.renameTo(today))
                    reply.putParcelable("uri", Uri.parse("content://storage/document/1"))
                }
                else -> return null
            }
            return reply
        }
        override fun getType(uri: Uri): String? = null
        override fun insert(uri: Uri, values: ContentValues?): Uri? = null
        override fun delete(uri: Uri, s: String?, a: Array<String>?) = 0
        override fun update(uri: Uri, values: ContentValues?, s: String?, a: Array<String>?) = 0
    }

    private val context = RuntimeEnvironment.getApplication()
    private lateinit var storage: Storage
    private val columns = arrayOf(
        DocumentsContract.Document.COLUMN_DOCUMENT_ID,
        DocumentsContract.Document.COLUMN_DISPLAY_NAME,
    )

    @Before fun pick() {
        storage = Robolectric.setupContentProvider(Storage::class.java, "storage")
        val tree = DocumentsContract.buildTreeDocumentUri("storage", "Backups")
        BackupStore.setPendingFolder(context, tree)
        assertEquals(tree, BackupStore.folderUri(context, pending = true))
    }

    @Test fun noReplyIsNotAnEmptyFolder() {
        assertThrows(IOException::class.java) { BackupStore.list(context, pending = true) }
    }

    @Test fun aPartialReplyCannotHideTodaysBackup() {
        storage.listing = MatrixCursor(columns).apply {
            extras = Bundle().apply { putBoolean(DocumentsContract.EXTRA_LOADING, true) }
        }
        assertThrows(IOException::class.java) { BackupStore.list(context, pending = true) }
    }

    @Test fun aProviderErrorCannotHideTodaysBackup() {
        storage.listing = MatrixCursor(columns).apply {
            extras = Bundle().apply { putString(DocumentsContract.EXTRA_ERROR, "Offline") }
        }
        assertThrows(IOException::class.java) { BackupStore.list(context, pending = true) }
    }

    @Test fun aCompleteReplyCanBeEmptyOrContainBackups() {
        storage.listing = MatrixCursor(columns)
        assertEquals(emptyList<String>(), BackupStore.list(context, pending = true))
        val name = "dosekeeper-backup-2026-12-19.json"
        storage.listing = MatrixCursor(columns).apply { addRow(arrayOf("1", name)) }
        assertEquals(listOf(name), BackupStore.list(context, pending = true))
    }

    @Test fun anApprovedFolderCanReplaceTodaysFileWhileRefreshing() {
        BackupStore.confirmPendingFolder(context)
        refreshingFolder()
        BackupStore.write(context, name, "new")
        assertTrue(storage.deleted)
        assertEquals("new", storage.today.readText())
    }

    @Test fun aBackupOfferedByThePickerIsStillReadableDuringARefresh() {
        refreshingFolder()
        assertEquals("old", BackupStore.read(context, name, pending = true))
    }

    @Test fun aRefreshThatOmitsTodaysFileCannotReplaceIt() {
        BackupStore.confirmPendingFolder(context)
        refreshingFolder(includeToday = false)
        assertThrows(IOException::class.java) { BackupStore.write(context, name, "new") }
        assertEquals("old", storage.today.readText())
        assertEquals(0L, storage.temp.length())
    }

    @Test fun firstBackupOfTheDayCanFinishWhenTheFolderRefreshes() {
        BackupStore.confirmPendingFolder(context)
        refreshingFolder()
        assertTrue(storage.today.delete()) // only yesterday's backup exists
        var loading = true
        storage.refreshing = {
            MatrixCursor(columns).apply {
                addRow(arrayOf("yesterday", "dosekeeper-backup-2026-12-18.json"))
                extras = Bundle().apply { putBoolean(DocumentsContract.EXTRA_LOADING, loading) }
                loading = false
            }
        }
        BackupStore.write(context, name, "new")
        assertEquals("new", storage.today.readText())
    }

    private val name = "dosekeeper-backup-2026-12-19.json"

    private fun refreshingFolder(includeToday: Boolean = true) {
        storage.today = File.createTempFile("today", ".json", context.cacheDir).apply { writeText("old") }
        storage.temp = File.createTempFile("staged", ".json", context.cacheDir)
        storage.refreshing = {
            MatrixCursor(columns).apply {
                if (includeToday) addRow(arrayOf("1", name))
                extras = Bundle().apply { putBoolean(DocumentsContract.EXTRA_LOADING, true) }
            }
        }
    }
}
