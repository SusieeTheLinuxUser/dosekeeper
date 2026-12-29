package dev.susiee.dosekeeper

import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.Bundle
import android.provider.DocumentsContract
import java.io.IOException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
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

        override fun onCreate() = true
        override fun query(u: Uri, p: Array<String>?, s: String?, a: Array<String>?, o: String?) =
            if (u.lastPathSegment == "children") listing else null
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
}
