package com.atermius.aterm_client

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.graphics.drawable.Icon
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper

/**
 * In-memory holds that keep the process in the foreground while something
 * must keep running without a visible activity (design §11): the Dart MCP
 * listener (`mcp`, through `atermius/mcp_foreground`), Remote Access
 * (`remote_access`, through `atermius/background_agent`) and the first
 * minute after a boot start (`boot`). One [BackgroundAgentService] runs
 * while any hold exists; its notification lists them and its Stop action
 * ends every hold for the current run (nothing stored changes).
 *
 * Holds carry only reason names, a random MCP lease ID and display strings:
 * no token, host, session or account data. Nothing is restored after
 * process death (START_NOT_STICKY).
 *
 * All methods run on the main looper (MethodChannel handlers, Service and
 * receiver callbacks), so no further synchronisation is needed.
 */
internal object BackgroundAgentLease {
    const val MCP = "mcp"
    const val REMOTE_ACCESS = "remote_access"
    const val BOOT = "boot"

    private const val START_TIMEOUT_MS = 10_000L
    internal const val BOOT_HOLD_MS = 60_000L
    internal val REASON = Regex("[a-z][a-z_]{0,31}")

    data class Texts(val channelName: String, val title: String, val stop: String)

    /** Per engine: the `atermius/background_agent` side. */
    class Listener(
        val stopped: (reasons: List<String>, cause: String) -> Unit,
        val notifications: (visible: Boolean) -> Unit,
    )

    /** Per engine: the `atermius/mcp_foreground` side. */
    class McpListener(
        val revoked: (leaseId: String, reason: String) -> Unit,
        val notifications: (leaseId: String, visible: Boolean) -> Unit,
    )

    private class Hold(val reason: String, val owner: Any?, var line: String?, val leaseId: String? = null)

    private val handler = Handler(Looper.getMainLooper())
    private val holds = LinkedHashMap<String, Hold>()
    private val listeners = HashMap<Any, Listener>()
    private val mcpListeners = HashMap<Any, McpListener>()
    private val waiting = ArrayList<(Boolean) -> Unit>()
    private val labels = HashMap<String, String>()
    private var texts: Texts? = null
    private var service: BackgroundAgentService? = null
    private var starting = false
    private var startEpoch = 0
    private var visible: Boolean? = null
    private var bootExpiry: Runnable? = null
    private var bootEngine = false

    /** Runs whenever holds come or go (MainActivity's Back handling). */
    var changed: (() -> Unit)? = null

    fun register(owner: Any, listener: Listener) { listeners[owner] = listener }
    fun registerMcp(owner: Any, listener: McpListener) { mcpListeners[owner] = listener }

    /** Something holds the process (starting or running). */
    fun active(): Boolean = holds.isNotEmpty()

    /** The service runs: a new hold may be added from the background. */
    fun running(): Boolean = service != null

    fun reasons(): List<String> = holds.keys.toList()

    fun currentTexts(context: Context): Texts =
        texts ?: BackgroundSettings.texts(context)

    fun setTexts(context: Context, next: Texts, nextLabels: Map<String, String>?) {
        texts = next
        if (nextLabels != null) {
            labels.clear()
            labels.putAll(nextLabels)
        }
        BackgroundSettings.saveTexts(context, next, labels[BOOT])
        service?.refresh()
    }

    /** Lines of the notification, one per hold, in the order they came. */
    fun lines(context: Context): List<String> = holds.values.map { hold ->
        hold.line ?: labels[hold.reason] ?: if (hold.reason == BOOT) {
            BackgroundSettings.bootLabel(context)
        } else hold.reason
    }

    /** Engine teardown: its Dart side is gone, so are its holds. */
    fun releaseOwner(owner: Any) {
        listeners.remove(owner)
        mcpListeners.remove(owner)
        val gone = holds.values.filter { it.owner === owner }.map { it.reason }
        if (gone.isEmpty()) return
        gone.forEach { holds.remove(it) }
        afterRemoval()
    }

    /** Dart (`atermius/background_agent`) asks to keep running for [reason]. */
    fun acquire(context: Context, owner: Any, reason: String, callback: (Boolean) -> Unit) {
        val current = holds[reason]
        val previousOwner = current?.owner
        if (previousOwner != null && previousOwner !== owner) {
            // Another engine (an older run) held it: the newest one wins.
            listeners[previousOwner]?.stopped?.invoke(listOf(reason), "replaced")
        }
        holds[reason] = Hold(reason, owner, null)
        ensureRunning(context, callback)
    }

    fun release(owner: Any, reason: String) {
        val current = holds[reason] ?: return
        if (current.owner !== owner) return
        holds.remove(reason)
        afterRemoval()
    }

    /** MCP's lease: one per process; a new one replaces the old. */
    fun startMcp(context: Context, owner: Any, id: String, line: String, callback: (Boolean) -> Unit) {
        val previous = holds[MCP]
        if (previous != null) {
            if (previous.leaseId == id) { callback(false); return }
            holds.remove(MCP)
            previous.owner?.let { mcpListeners[it]?.revoked?.invoke(previous.leaseId ?: "", "replaced") }
        }
        holds[MCP] = Hold(MCP, owner, line, id)
        ensureRunning(context) { active ->
            // Ended or replaced while starting: never report a stale lease.
            val current = holds[MCP]
            callback(active && current != null && current.leaseId == id)
        }
    }

    fun stopMcp(owner: Any, id: String) {
        val current = holds[MCP] ?: return
        if (current.owner === owner && current.leaseId == id) {
            holds.remove(MCP)
            afterRemoval()
        }
    }

    fun mcpActive(): Boolean = holds.containsKey(MCP)

    /**
     * The boot receiver: keeps the process for [BOOT_HOLD_MS] and, once the
     * service runs, starts the cached engine with `main(['--background'])`.
     * Dart then acquires what it needs (Remote Access, MCP) before the hold
     * expires; otherwise the service stops itself.
     */
    fun acquireBoot(context: Context) {
        val app = context.applicationContext
        if (holds[BOOT] == null) holds[BOOT] = Hold(BOOT, null, null)
        bootExpiry?.let { handler.removeCallbacks(it) }
        val expiry = Runnable {
            bootExpiry = null
            if (holds.remove(BOOT) != null) afterRemoval()
        }
        bootExpiry = expiry
        handler.postDelayed(expiry, BOOT_HOLD_MS)
        bootEngine = true
        ensureRunning(app) { active -> if (active) startBootEngine(app) }
    }

    private fun startBootEngine(context: Context) {
        if (!bootEngine) return
        bootEngine = false
        try {
            EngineHolder.obtainBackground(context)
        } catch (_: RuntimeException) {
            // No engine, nothing to keep running for.
            if (holds.remove(BOOT) != null) afterRemoval()
        }
    }

    private fun ensureRunning(context: Context, callback: (Boolean) -> Unit) {
        val running = service
        if (running != null) {
            running.refresh()
            changed?.invoke()
            callback(true)
            return
        }
        waiting.add(callback)
        changed?.invoke()
        if (starting) return
        starting = true
        val epoch = ++startEpoch
        try {
            val intent = Intent(context, BackgroundAgentService::class.java)
            if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(intent)
            else context.startService(intent)
            handler.postDelayed({
                if (starting && startEpoch == epoch) failStart()
            }, START_TIMEOUT_MS)
        } catch (_: RuntimeException) {
            // Includes ForegroundServiceStartNotAllowedException (API 31+).
            failStart()
        }
    }

    /** The service could not start: nothing is protected, say so to every waiter. */
    private fun failStart() {
        starting = false
        bootEngine = false
        holds.clear()
        cancelBootExpiry()
        val callbacks = waiting.toList()
        waiting.clear()
        callbacks.forEach { it(false) }
        changed?.invoke()
        EngineHolder.releaseIfIdle()
    }

    private fun afterRemoval() {
        if (!holds.containsKey(BOOT)) cancelBootExpiry()
        changed?.invoke()
        if (holds.isNotEmpty()) {
            service?.refresh()
            return
        }
        val ending = service
        service = null
        ending?.finish()
        EngineHolder.releaseIfIdle()
    }

    private fun cancelBootExpiry() {
        bootExpiry?.let { handler.removeCallbacks(it) }
        bootExpiry = null
    }

    /**
     * Whether the notification (and its Stop action) can be shown: app
     * notifications on, POST_NOTIFICATIONS granted on API 33+, and the
     * channel not blocked.
     */
    fun notificationsVisible(context: Context): Boolean = try {
        val manager = context.getSystemService(NotificationManager::class.java)
        val permitted = Build.VERSION.SDK_INT < 33 ||
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        val channelOpen = Build.VERSION.SDK_INT < 26 ||
            manager.getNotificationChannel(BackgroundAgentService.CHANNEL)?.importance !=
            NotificationManager.IMPORTANCE_NONE
        permitted && manager.areNotificationsEnabled() && channelOpen
    } catch (_: RuntimeException) { false }

    /** Records what the caller of a granted start was told. */
    fun acknowledgedVisibility(value: Boolean) { visible = value }

    /**
     * Re-evaluates notification visibility (permission answer, activity
     * resume, block broadcasts) and reports real changes to every engine.
     */
    fun recheckNotifications(context: Context) {
        val now = notificationsVisible(context)
        if (visible == now) return
        visible = now
        if (now) service?.refresh()
        listeners.values.toList().forEach { it.notifications(now) }
        val mcp = holds[MCP] ?: return
        val mcpOwner = mcp.owner ?: return
        if (service != null) {
            mcpListeners[mcpOwner]?.notifications?.invoke(mcp.leaseId ?: "", now)
        }
    }

    fun started(instance: BackgroundAgentService) {
        starting = false
        if (holds.isEmpty()) {
            if (service === instance) service = null
            instance.finish()
            val callbacks = waiting.toList()
            waiting.clear()
            callbacks.forEach { it(false) }
            return
        }
        service = instance
        val callbacks = waiting.toList()
        waiting.clear()
        callbacks.forEach { it(true) }
        changed?.invoke()
    }

    fun failedStartup(instance: BackgroundAgentService) {
        if (service != null && service !== instance) return
        val wasActive = service === instance
        service = null
        if (starting || waiting.isNotEmpty()) failStart()
        else if (wasActive) end("service_destroyed")
    }

    /** The notification's Stop: every hold ends for this run only. */
    fun userStop(instance: BackgroundAgentService) {
        if (service != null && service !== instance) return
        end("run_stopped")
    }

    /** Service-originated end (task removal, OS timeout, destruction). */
    fun serviceEnded(instance: BackgroundAgentService, cause: String) {
        // Only the instance that runs may end the holds; a late onDestroy of
        // an earlier instance must not end newer ones.
        if (service !== instance) return
        end(cause)
    }

    private fun end(cause: String) {
        val ended = holds.values.toList()
        holds.clear()
        cancelBootExpiry()
        starting = false
        val callbacks = waiting.toList()
        waiting.clear()
        callbacks.forEach { it(false) }
        val reasons = ended.map { it.reason }
        for (hold in ended) {
            val holder = hold.owner ?: continue
            if (hold.reason == MCP) {
                mcpListeners[holder]?.revoked?.invoke(hold.leaseId ?: "", cause)
            }
        }
        if (reasons.isNotEmpty()) {
            listeners.values.toList().forEach { it.stopped(reasons, cause) }
        }
        val ending = service
        service = null
        ending?.finish()
        changed?.invoke()
        EngineHolder.releaseIfIdle()
    }
}

/**
 * Unexported, user-visible foreground service of the background agent.
 * Type `specialUse` (API 34+): no other type describes a user-enabled
 * loopback MCP server or an end-to-end encrypted remote-access endpoint.
 * It never restarts itself. After a boot start the lease creates the cached
 * Flutter engine that runs `main(['--background'])` once it runs.
 */
class BackgroundAgentService : Service() {
    private var finishing = false
    private var blockReceiver: BroadcastReceiver? = null

    override fun onCreate() {
        super.onCreate()
        // The notification channel of earlier versions (MCP only) is replaced.
        if (Build.VERSION.SDK_INT >= 26) {
            try {
                getSystemService(NotificationManager::class.java).deleteNotificationChannel(LEGACY_CHANNEL)
            } catch (_: RuntimeException) {
            }
        }
        // The user can block the app's or the channel's notifications from
        // system settings while Atermius is in the background. Both
        // broadcasts are sent by the system only to this package (API 28+).
        if (Build.VERSION.SDK_INT >= 28) {
            val receiver = object : BroadcastReceiver() {
                override fun onReceive(context: Context, intent: Intent) {
                    BackgroundAgentLease.recheckNotifications(applicationContext)
                }
            }
            val filter = IntentFilter().apply {
                addAction(NotificationManager.ACTION_APP_BLOCK_STATE_CHANGED)
                addAction(NotificationManager.ACTION_NOTIFICATION_CHANNEL_BLOCK_STATE_CHANGED)
            }
            try {
                if (Build.VERSION.SDK_INT >= 33) {
                    registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
                } else {
                    @Suppress("UnspecifiedRegisterReceiverFlag")
                    registerReceiver(receiver, filter)
                }
                blockReceiver = receiver
            } catch (_: RuntimeException) {
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            // Notification Stop: every reason ends for this run, then the
            // service. Settings stay as they are.
            BackgroundAgentLease.userStop(this)
            finish()
            return START_NOT_STICKY
        }
        try {
            // Always promote first: startForegroundService requires it even if
            // every hold was released while the service was being created.
            promote()
            if (finishing) {
                BackgroundAgentLease.failedStartup(this)
                finish()
                return START_NOT_STICKY
            }
            BackgroundAgentLease.started(this)
        } catch (_: RuntimeException) {
            BackgroundAgentLease.failedStartup(this)
            finish()
            return START_NOT_STICKY
        }
        return START_NOT_STICKY
    }

    private fun promote() {
        val notification = build()
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else startForeground(NOTIFICATION_ID, notification)
    }

    internal fun refresh() {
        if (finishing) return
        try {
            getSystemService(NotificationManager::class.java).notify(NOTIFICATION_ID, build())
        } catch (_: RuntimeException) {
        }
    }

    private fun build(): Notification {
        val texts = BackgroundAgentLease.currentTexts(this)
        val lines = BackgroundAgentLease.lines(this)
        val manager = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= 26) {
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL, texts.channelName, NotificationManager.IMPORTANCE_LOW))
        }
        val immutable = PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        // Explicit intent to this unexported service; immutable so no other app
        // can redirect or fill it in.
        val stop = PendingIntent.getService(this, REQUEST_STOP,
            Intent(this, BackgroundAgentService::class.java).setAction(ACTION_STOP), immutable)
        val open = packageManager.getLaunchIntentForPackage(packageName)?.let {
            it.setPackage(packageName)
            PendingIntent.getActivity(this, REQUEST_OPEN, it, immutable)
        }
        val builder = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(this, CHANNEL)
            else @Suppress("DEPRECATION") Notification.Builder(this)
        builder.setSmallIcon(R.drawable.ic_atermius_notification)
            .setContentTitle(texts.title)
            .setContentText(lines.joinToString(" · "))
            .setStyle(Notification.BigTextStyle().bigText(lines.joinToString("\n")))
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setCategory(Notification.CATEGORY_SERVICE)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .addAction(Notification.Action.Builder(
                Icon.createWithResource(this, android.R.drawable.ic_menu_close_clear_cancel),
                texts.stop, stop).build())
        if (open != null) builder.setContentIntent(open)
        if (Build.VERSION.SDK_INT >= 31) {
            builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
        }
        return builder.build()
    }

    internal fun finish() {
        finishing = true
        if (Build.VERSION.SDK_INT >= 24) stopForeground(STOP_FOREGROUND_REMOVE)
        else @Suppress("DEPRECATION") stopForeground(true)
        stopSelf()
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        // With Background Service on, the cached engine outlives the task:
        // the holds stay. Otherwise the Flutter UI and its engine end here,
        // and nothing may keep running without them.
        if (!EngineHolder.holdsEngine()) {
            BackgroundAgentLease.serviceEnded(this, "task_removed")
            finish()
        }
        super.onTaskRemoved(rootIntent)
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        BackgroundAgentLease.serviceEnded(this, "timeout")
        finish()
    }

    override fun onDestroy() {
        blockReceiver?.let { try { unregisterReceiver(it) } catch (_: RuntimeException) {} }
        blockReceiver = null
        BackgroundAgentLease.serviceEnded(this, "service_destroyed")
        super.onDestroy()
    }

    companion object {
        internal const val CHANNEL = "atermius_background"
        private const val LEGACY_CHANNEL = "atermius_mcp"
        private const val NOTIFICATION_ID = 4108
        private const val REQUEST_STOP = 1
        private const val REQUEST_OPEN = 2
        private const val ACTION_STOP = "com.atermius.aterm_client.action.BACKGROUND_STOP"
    }
}
