package com.atermius.aterm_client

import android.app.Activity
import android.content.ClipData
import android.content.ClipDescription
import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Point
import android.graphics.RectF
import android.graphics.Typeface
import android.net.Uri
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.text.TextPaint
import android.text.TextUtils
import android.view.DragEvent
import android.view.View
import android.webkit.MimeTypeMap
import io.flutter.embedding.android.FlutterActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.BufferedOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileNotFoundException
import java.io.FileOutputStream
import java.io.IOException
import java.security.SecureRandom
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

/**
 * Drags remote files out of the SFTP/SCP file tabs into other apps
 * ("atermius/file_drag_out", the contract of the desktop runners'
 * file_drag_out and lib/platform/native_file_drag_io.dart).
 *
 * - "start" {id, paths, directories, sizes?} begins a system drag from the
 *   Flutter view while the finger (or mouse button) that long-pressed the
 *   row is still down: one content URI per entry, served by
 *   [FileDragOutProvider], readable by the app it is dropped on
 *   (DRAG_FLAG_GLOBAL_URI_READ: Android grants read access to the drop
 *   target only). Nothing is downloaded yet. Paths must be entries directly
 *   in a `drag-*` folder of this app's `cache/drag-out`.
 * - When the receiving app first opens one of the URIs, Dart is asked to
 *   "produce" {id} every entry into its path; the read waits for that on
 *   the provider's binder thread and then gets the file itself. A folder
 *   is offered as `name.zip`, zipped from the downloaded folder while the
 *   receiver reads it (a content URI is always one file).
 * - "ended" {id, result: dropped|cancelled} when the system drag is over.
 *   This window claims its own drag so it can never be dropped back in.
 * - "finished" {id} once the receiver has closed everything it opened and
 *   left the URIs alone for [IDLE_MS] (or never opened them): Dart then
 *   removes the downloaded copy, and the URIs stop working.
 * - "reading" {id} from Dart, before it removes a downloaded copy it was
 *   never told the end of: true while the receiver still has one of the
 *   URIs open (a slow reader, or a folder still being zipped from it).
 */
class FileDragOut(private val activity: Activity, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, CHANNEL)
    private val main = Handler(Looper.getMainLooper())
    private val root = File(activity.cacheDir, "drag-out")
    private var closed = false

    /** Claims this app's own drags: a drop back into Atermius does nothing. */
    private val dragListener = View.OnDragListener { _, event ->
        val session = event.localState as? DragOutSession ?: return@OnDragListener false
        when (event.action) {
            DragEvent.ACTION_DROP -> false
            DragEvent.ACTION_DRAG_ENDED -> {
                session.ended(event.result)
                true
            }
            else -> true
        }
    }

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> result.success(start(call.argument<Any>("id"), call.argument<Any>("paths"),
                    call.argument<Any>("directories"), call.argument<Any>("sizes")))
                "reading" -> result.success((call.argument<Any>("id") as? Int)
                    ?.let { FileDragOutStore.reading(this, it) } ?: false)
                else -> result.notImplemented()
            }
        }
    }

    private fun start(id: Any?, paths: Any?, directories: Any?, sizes: Any?): Boolean {
        if (closed || id !is Int || paths !is List<*> || directories !is List<*>) return false
        if (paths.isEmpty() || paths.size > MAX_ITEMS || directories.size != paths.size) return false
        if (sizes != null && (sizes !is List<*> || sizes.size != paths.size)) return false
        val view = activity.findViewById<View>(FlutterActivity.FLUTTER_VIEW_ID) ?: return false
        val items = ArrayList<DragOutItem>(paths.size)
        val names = HashSet<String>()
        for (index in paths.indices) {
            val file = (paths[index] as? String)?.let(::ownPath) ?: return false
            val directory = directories[index] as? Boolean ?: return false
            val name = if (directory) "${file.name}.zip" else file.name
            // Two entries the receiver would see under one name: Dart's
            // folder never produces that, so refuse rather than guess.
            if (!names.add(name)) return false
            val size = (sizes as? List<*>)?.get(index).let { (it as? Number)?.toLong() }
            items.add(DragOutItem(index, file, directory, name, mimeOf(name, directory),
                size?.takeIf { !directory && it >= 0 }))
        }
        val session = DragOutSession(this, id, newToken(), items)
        val authority = activity.packageName + AUTHORITY_SUFFIX
        val uris = items.map { session.uri(authority, it) }
        val clip = ClipData(ClipDescription(items.first().name, items.map { it.mime }.distinct().toTypedArray()),
            ClipData.Item(uris.first()))
        for (uri in uris.drop(1)) clip.addItem(ClipData.Item(uri))
        FileDragOutStore.add(session)
        view.setOnDragListener(dragListener)
        val started = try {
            view.startDragAndDrop(clip, LabelShadow(activity, items), session,
                View.DRAG_FLAG_GLOBAL or View.DRAG_FLAG_GLOBAL_URI_READ)
        } catch (_: RuntimeException) {
            false
        }
        // Started only while the touch that began it is still down.
        if (!started) FileDragOutStore.remove(session)
        return started
    }

    /** A path Dart may hand out: an entry directly inside one of its drag folders. */
    private fun ownPath(path: String): File? {
        val file = File(path)
        val name = file.name
        if (!file.isAbsolute || name.isEmpty() || name == "." || name == ".." || path.contains('\u0000')) return null
        return try {
            val folder = file.parentFile?.canonicalFile ?: return null
            if (folder.parentFile != root.canonicalFile || !folder.name.startsWith("drag-")) return null
            File(folder, name)
        } catch (_: IOException) {
            null
        }
    }

    /** Asks Dart to download the drag's entries; [done] runs on the main thread. */
    internal fun produce(id: Int, done: (Boolean) -> Unit) {
        main.post {
            if (closed) {
                done(false)
                return@post
            }
            channel.invokeMethod("produce", mapOf("id" to id), object : MethodChannel.Result {
                override fun success(result: Any?) = done(result == true)
                override fun error(code: String, message: String?, details: Any?) = done(false)
                override fun notImplemented() = done(false)
            })
        }
    }

    internal fun ended(id: Int, dropped: Boolean) {
        if (!closed) channel.invokeMethod("ended", mapOf("id" to id, "result" to if (dropped) "dropped" else "cancelled"))
    }

    internal fun finished(id: Int) {
        if (!closed) channel.invokeMethod("finished", mapOf("id" to id))
    }

    internal fun postDelayed(delay: Long, action: Runnable) = main.postDelayed(action, delay)
    internal fun cancel(action: Runnable) = main.removeCallbacks(action)
    internal fun post(action: () -> Unit) = main.post(action)

    /** The engine is going away: its downloads with it. */
    fun close() {
        closed = true
        channel.setMethodCallHandler(null)
        activity.findViewById<View>(FlutterActivity.FLUTTER_VIEW_ID)?.setOnDragListener(null)
        FileDragOutStore.removeOwner(this)
    }

    /** The system draws this while the entries are dragged, above the finger. */
    private class LabelShadow(context: Context, items: List<DragOutItem>) : View.DragShadowBuilder() {
        private val density = context.resources.displayMetrics.density
        private val text = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            textSize = 14 * density
            typeface = Typeface.DEFAULT_BOLD
        }
        private val badge = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = 0xE6303030.toInt() }
        private val label: CharSequence
        private val padding = 12 * density
        private val gap = 28 * density
        private val width: Int
        private val height: Int

        init {
            val more = if (items.size > 1) "  +${items.size - 1}" else ""
            val name = TextUtils.ellipsize(items.first().name, text,
                240 * density - text.measureText(more), TextUtils.TruncateAt.MIDDLE)
            label = "$name$more"
            width = (text.measureText(label, 0, label.length) + 2 * padding).toInt() + 1
            height = (text.fontSpacing + 2 * padding * 0.75f).toInt() + 1
        }

        override fun onProvideShadowMetrics(outShadowSize: Point, outShadowTouchPoint: Point) {
            outShadowSize.set(width, height + gap.toInt())
            outShadowTouchPoint.set(width / 2, height + gap.toInt() - 1)
        }

        override fun onDrawShadow(canvas: Canvas) {
            val radius = 8 * density
            canvas.drawRoundRect(RectF(0f, 0f, width.toFloat(), height.toFloat()), radius, radius, badge)
            val baseline = height / 2f - (text.descent() + text.ascent()) / 2f
            canvas.drawText(label, 0, label.length, padding, baseline, text)
        }
    }

    companion object {
        const val CHANNEL = "atermius/file_drag_out"
        const val AUTHORITY_SUFFIX = ".dragout"
        /** The most entries Dart offers in one drag. */
        const val MAX_ITEMS = 64
        /** How long the URIs stay readable after the receiver's last close. */
        const val IDLE_MS = 10L * 60L * 1000L
        private val random = SecureRandom()

        private fun newToken(): String {
            val bytes = ByteArray(16)
            random.nextBytes(bytes)
            return bytes.joinToString("") { "%02x".format(it) }
        }

        internal fun mimeOf(name: String, directory: Boolean): String {
            if (directory) return "application/zip"
            val dot = name.lastIndexOf('.')
            val extension = if (dot > 0) name.substring(dot + 1).lowercase() else ""
            return MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension) ?: "application/octet-stream"
        }
    }
}

/** One entry of a drag: [file] is where Dart downloads it. */
internal class DragOutItem(
    val index: Int,
    val file: File,
    val directory: Boolean,
    /** What the receiver sees; a folder is `name.zip`. */
    val name: String,
    val mime: String,
    /** The remote size, until the file is here. */
    val remoteSize: Long?,
)

/** The live drags whose URIs [FileDragOutProvider] answers, by token. */
internal object FileDragOutStore {
    private val sessions = HashMap<String, DragOutSession>()

    @Synchronized fun add(session: DragOutSession) { sessions[session.token] = session }
    @Synchronized fun remove(session: DragOutSession) { sessions.remove(session.token)?.forget() }
    @Synchronized fun get(token: String): DragOutSession? = sessions[token]

    /** Whether a receiver still has a URI of [owner]'s drag [id] open. */
    @Synchronized fun reading(owner: FileDragOut, id: Int): Boolean =
        sessions.values.any { it.owner === owner && it.id == id && it.reading }

    @Synchronized fun removeOwner(owner: FileDragOut) {
        val gone = sessions.values.filter { it.owner === owner }
        for (session in gone) sessions.remove(session.token)
        for (session in gone) session.forget()
    }
}

internal class DragOutSession(
    val owner: FileDragOut,
    val id: Int,
    val token: String,
    val items: List<DragOutItem>,
) {
    private val lock = Object()
    private var produce = PRODUCE_IDLE
    /** Descriptors (and zip writers) the receiver still has open. */
    private var open = 0
    private var dragEnded = false
    private var done = false
    private val idle = Runnable { expire() }

    /** The receiver has a descriptor (or a zip being written) open. */
    val reading: Boolean get() = synchronized(lock) { open > 0 }

    fun uri(authority: String, item: DragOutItem): Uri = Uri.Builder().scheme("content").authority(authority)
        .appendPath(token).appendPath(item.index.toString()).appendPath(item.name).build()

    /** The item a URI of this drag names, or null. */
    fun item(segments: List<String>): DragOutItem? {
        if (segments.size != 3 || segments[0] != token) return null
        val item = segments[1].toIntOrNull()?.let { items.getOrNull(it) } ?: return null
        return item.takeIf { it.name == segments[2] }
    }

    /** The size the receiver is told: the downloaded file's, else the remote one; a zip's is unknown. */
    fun size(item: DragOutItem): Long? {
        if (item.directory) return null
        synchronized(lock) {
            if (produce == PRODUCE_OK && item.file.isFile) return item.file.length()
        }
        return item.remoteSize
    }

    /**
     * Opens [item] for the receiver, downloading the whole drag first (once).
     * Runs on a binder thread; never on the main thread, which the download
     * needs.
     */
    fun open(item: DragOutItem, signal: CancellationSignal?): ParcelFileDescriptor {
        if (Looper.myLooper() == Looper.getMainLooper()) throw FileNotFoundException("Not on the main thread")
        synchronized(lock) {
            if (done) throw FileNotFoundException("The drag is over")
            open++
        }
        owner.cancel(idle)
        var handedOver = false
        try {
            if (!produced(signal)) throw FileNotFoundException("The download did not complete")
            val descriptor = if (item.directory) zip(item) else
                ParcelFileDescriptor.open(item.file, ParcelFileDescriptor.MODE_READ_ONLY,
                    Handler(Looper.getMainLooper())) { closed() }
            handedOver = true
            return descriptor
        } finally {
            if (!handedOver) closed()
        }
    }

    private fun produced(signal: CancellationSignal?): Boolean {
        synchronized(lock) {
            if (produce == PRODUCE_IDLE) {
                produce = PRODUCE_RUNNING
                owner.produce(id) { ok ->
                    synchronized(lock) {
                        if (produce == PRODUCE_RUNNING) produce = if (ok) PRODUCE_OK else PRODUCE_FAILED
                        lock.notifyAll()
                    }
                }
            }
            while (produce == PRODUCE_RUNNING) {
                signal?.throwIfCanceled()
                lock.wait(POLL_MS)
            }
            return produce == PRODUCE_OK
        }
    }

    /**
     * Zips the downloaded folder into a pipe while the receiver reads it. A
     * failure reaches the reader as an error, never as a short archive.
     */
    private fun zip(item: DragOutItem): ParcelFileDescriptor {
        val folder = item.file
        if (!folder.isDirectory) throw FileNotFoundException("The folder is missing")
        val (reader, writer) = ParcelFileDescriptor.createReliablePipe()
        Thread({
            try {
                val zip = ZipOutputStream(BufferedOutputStream(FileOutputStream(writer.fileDescriptor), BUFFER))
                addTree(zip, folder, folder.name + "/")
                zip.finish()
                zip.flush()
                writer.close()
            } catch (error: Exception) {
                // The receiver stopped reading, or the copy went away.
                try { writer.closeWithError(error.message ?: "zip failed") } catch (_: Exception) {}
            } finally {
                closed()
            }
        }, "atermius-drag-zip").start()
        return reader
    }

    private fun addTree(zip: ZipOutputStream, folder: File, prefix: String) {
        zip.putNextEntry(ZipEntry(prefix).apply { time = folder.lastModified() })
        zip.closeEntry()
        val children = folder.listFiles()?.sortedBy { it.name } ?: throw IOException("Unreadable folder")
        val buffer = ByteArray(BUFFER)
        for (child in children) {
            when {
                child.isDirectory -> addTree(zip, child, prefix + child.name + "/")
                child.isFile -> {
                    zip.putNextEntry(ZipEntry(prefix + child.name).apply { time = child.lastModified() })
                    FileInputStream(child).use { input ->
                        while (true) {
                            val read = input.read(buffer)
                            if (read < 0) break
                            zip.write(buffer, 0, read)
                        }
                    }
                    zip.closeEntry()
                }
            }
        }
    }

    private fun closed() {
        val idleNow = synchronized(lock) {
            open--
            open == 0 && dragEnded
        }
        if (idleNow) restartIdle()
    }

    /** Called on the main thread when the system drag is over. */
    fun ended(result: Boolean) {
        synchronized(lock) {
            if (dragEnded) return
            dragEnded = true
        }
        // Only a drop grants the URIs, so a read means one happened even
        // when the receiver reports failure (or reads inside its drop
        // handler for longer than Android waits for the result).
        val dropped = result || openedOrProducing()
        owner.ended(id, dropped)
        if (!dropped) {
            // Nothing was granted to anyone; Dart drops its folder.
            FileDragOutStore.remove(this)
            return
        }
        if (synchronized(lock) { open == 0 }) restartIdle()
    }

    private fun openedOrProducing() = synchronized(lock) { open > 0 || produce != PRODUCE_IDLE }

    private fun restartIdle() {
        owner.cancel(idle)
        owner.postDelayed(FileDragOut.IDLE_MS, idle)
    }

    private fun expire() {
        if (synchronized(lock) { open > 0 }) return
        FileDragOutStore.remove(this)
        owner.finished(id)
    }

    /** No more reads: a waiting one fails. */
    fun forget() {
        synchronized(lock) {
            done = true
            if (produce == PRODUCE_RUNNING || produce == PRODUCE_IDLE) produce = PRODUCE_FAILED
            lock.notifyAll()
        }
        owner.post { owner.cancel(idle) }
    }

    companion object {
        private const val PRODUCE_IDLE = 0
        private const val PRODUCE_RUNNING = 1
        private const val PRODUCE_OK = 2
        private const val PRODUCE_FAILED = 3
        private const val POLL_MS = 250L
        private const val BUFFER = 64 * 1024
    }
}
