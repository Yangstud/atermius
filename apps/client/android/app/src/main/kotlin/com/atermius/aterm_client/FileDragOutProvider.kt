package com.atermius.aterm_client

import android.content.ClipDescription
import android.content.ContentProvider
import android.content.ContentValues
import android.content.res.AssetFileDescriptor
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.Bundle
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import java.io.FileNotFoundException

/**
 * Serves the entries of a drag started by [FileDragOut] to the app they are
 * dropped on: `content://<package>.dragout/<token>/<index>/<name>`, read
 * only. Not exported; other apps only reach the URIs the system granted them
 * for a drop. Opening one downloads the drag's entries first (see
 * [DragOutSession.open]); the name and size are answered without that.
 */
class FileDragOutProvider : ContentProvider() {
    override fun onCreate() = true

    private fun resolve(uri: Uri): Pair<DragOutSession, DragOutItem>? {
        val context = context ?: return null
        if (uri.scheme != "content" || uri.authority != context.packageName + FileDragOut.AUTHORITY_SUFFIX) return null
        val segments = uri.pathSegments
        val session = segments.firstOrNull()?.let(FileDragOutStore::get) ?: return null
        val item = session.item(segments) ?: return null
        return session to item
    }

    override fun query(uri: Uri, projection: Array<out String>?, selection: String?,
                       selectionArgs: Array<out String>?, sortOrder: String?): Cursor? {
        val (session, item) = resolve(uri) ?: return null
        val columns = (projection ?: COLUMNS).filter { it in COLUMNS }.distinct().toTypedArray()
        return MatrixCursor(columns, 1).apply {
            addRow(columns.map { if (it == OpenableColumns.DISPLAY_NAME) item.name else session.size(item) })
        }
    }

    override fun getType(uri: Uri): String? = resolve(uri)?.second?.mime

    override fun getStreamTypes(uri: Uri, mimeTypeFilter: String): Array<String>? =
        getType(uri)?.takeIf { ClipDescription.compareMimeTypes(it, mimeTypeFilter) }?.let { arrayOf(it) }

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor? = openFile(uri, mode, null)

    override fun openFile(uri: Uri, mode: String, signal: CancellationSignal?): ParcelFileDescriptor? {
        if (mode != "r") throw SecurityException("Read only")
        val (session, item) = resolve(uri) ?: throw FileNotFoundException(uri.toString())
        return session.open(item, signal)
    }

    // ContentResolver opens every URI through these two. The framework's
    // versions drop the receiver's CancellationSignal on the way to
    // openFile, so a receiver could not give up on a read that waits for
    // the download; these are theirs with the signal passed on.
    override fun openAssetFile(uri: Uri, mode: String, signal: CancellationSignal?): AssetFileDescriptor? =
        openFile(uri, mode, signal)?.let { AssetFileDescriptor(it, 0, AssetFileDescriptor.UNKNOWN_LENGTH) }

    override fun openTypedAssetFile(uri: Uri, mimeTypeFilter: String, opts: Bundle?,
                                    signal: CancellationSignal?): AssetFileDescriptor? {
        if (mimeTypeFilter != "*/*" && getStreamTypes(uri, mimeTypeFilter) == null) {
            throw FileNotFoundException("Can't open $uri as type $mimeTypeFilter")
        }
        return openAssetFile(uri, "r", signal)
    }

    override fun insert(uri: Uri, values: ContentValues?): Uri? = throw UnsupportedOperationException()
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int =
        throw UnsupportedOperationException()
    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?): Int =
        throw UnsupportedOperationException()

    companion object {
        private val COLUMNS = arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
    }
}
