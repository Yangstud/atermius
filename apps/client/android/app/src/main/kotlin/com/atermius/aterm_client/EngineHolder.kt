package com.atermius.aterm_client

import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import java.security.MessageDigest
import java.util.WeakHashMap

/**
 * The Flutter engine that outlives its activity while Background Service is
 * on (design §11): created by [MainActivity.provideFlutterEngine] for a
 * launch with Background on, taken over from an activity that is destroyed
 * while background reasons hold, or created without any activity after a
 * boot start (`main(['--background'])`). Destroyed once no activity shows it
 * and nothing holds the background agent.
 *
 * Main looper only.
 */
internal object EngineHolder {
    private val handler = Handler(Looper.getMainLooper())
    private var engine: FlutterEngine? = null
    private val attached = HashSet<MainActivity>()
    private var resumed: MainActivity? = null
    private var releasePosted = false

    fun held(): FlutterEngine? = engine

    fun holdsEngine(): Boolean = engine != null

    fun holds(candidate: FlutterEngine?): Boolean = candidate != null && engine === candidate

    /**
     * The held engine, or a new one for an activity launch (its delegate
     * runs the Dart entrypoint with the launch's arguments).
     */
    fun obtainForActivity(context: Context): FlutterEngine = engine ?: create(context)

    /** The held engine, or a new one running `main(['--background'])`. */
    fun obtainBackground(context: Context): FlutterEngine {
        engine?.let { return it }
        val created = create(context)
        created.dartExecutor.executeDartEntrypoint(
            DartExecutor.DartEntrypoint.createDefault(), listOf(BACKGROUND_ARGUMENT))
        return created
    }

    private fun create(context: Context): FlutterEngine {
        val created = FlutterEngine(context.applicationContext)
        adopt(created, context)
        return created
    }

    /** Keeps [candidate] beyond its activity (see [MainActivity.shouldDestroyEngineWithHost]). */
    fun adopt(candidate: FlutterEngine, context: Context) {
        if (engine === candidate) return
        engine = candidate
        EngineChannels.attach(candidate, context.applicationContext)
        candidate.addEngineLifecycleListener(object : FlutterEngine.EngineLifecycleListener {
            override fun onPreEngineRestart() {}
            override fun onEngineWillDestroy() {
                if (engine === candidate) engine = null
            }
        })
    }

    fun activityAttached(activity: MainActivity) { attached.add(activity) }

    fun activityDetached(activity: MainActivity) {
        attached.remove(activity)
        if (resumed === activity) resumed = null
    }

    fun activityResumed(activity: MainActivity, isResumed: Boolean) {
        if (isResumed) resumed = activity
        else if (resumed === activity) resumed = null
    }

    /** An activity of this app is resumed: a foreground service may start. */
    fun anyResumed(): Boolean = resumed != null

    fun resumedActivity(): MainActivity? = resumed

    fun forEachAttached(action: (MainActivity) -> Unit) { attached.toList().forEach(action) }

    /**
     * Destroys the held engine once no activity shows it and no background
     * reason holds it. Posted, so an engine never ends inside one of its own
     * platform-channel calls.
     */
    fun releaseIfIdle() {
        if (releasePosted) return
        releasePosted = true
        handler.post {
            releasePosted = false
            val current = engine ?: return@post
            if (attached.isNotEmpty() || BackgroundAgentLease.active()) return@post
            engine = null
            try {
                current.destroy()
            } catch (_: RuntimeException) {
            }
        }
    }

    const val BACKGROUND_ARGUMENT = "--background"
}

/**
 * Channels that belong to an engine rather than to the activity showing it,
 * registered once per engine: they must keep working while a cached engine
 * runs without an activity (MCP, the background agent, the device name).
 * Released when the engine is destroyed.
 */
internal object EngineChannels {
    private val registered = WeakHashMap<FlutterEngine, Registration>()
    private val LEASE_ID = Regex("[A-Za-z0-9_-]{16,128}")

    private class Registration(val owner: Any, val channels: List<MethodChannel>)

    fun attach(engine: FlutterEngine, context: Context) {
        if (registered.containsKey(engine)) return
        val app = context.applicationContext
        val owner = Any()
        val messenger = engine.dartExecutor.binaryMessenger
        val deviceInfo = MethodChannel(messenger, "atermius/device_info").also { channel ->
            channel.setMethodCallHandler { call, result ->
                if (call.method == "name") {
                    val name = runCatching {
                        Settings.Global.getString(app.contentResolver, "device_name")
                    }.getOrNull()
                    result.success(name?.takeIf { it.isNotBlank() } ?: Build.MODEL)
                } else {
                    result.notImplemented()
                }
            }
        }
        val mcp = MethodChannel(messenger, "atermius/mcp_foreground")
        BackgroundAgentLease.registerMcp(owner, BackgroundAgentLease.McpListener(
            revoked = { id, reason ->
                mcp.invokeMethod("revoked", mapOf("leaseId" to id, "reason" to reason))
            },
            notifications = { id, visible ->
                mcp.invokeMethod("notifications", mapOf("leaseId" to id, "visible" to visible))
            },
        ))
        mcp.setMethodCallHandler { call, result ->
            val id = call.argument<String>("leaseId")
            if (id == null || !id.matches(LEASE_ID)) {
                result.error("invalid_lease", "Invalid MCP lease", null)
                return@setMethodCallHandler
            }
            when (call.method) {
                "start" -> startMcp(app, owner, id, call.argument<Int>("port"), result,
                    listOf("channelName", "title", "body", "stopLabel").map { call.argument<String>(it) })
                "stop" -> {
                    BackgroundAgentLease.stopMcp(owner, id)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        val agent = MethodChannel(messenger, "atermius/background_agent")
        BackgroundAgentLease.register(owner, BackgroundAgentLease.Listener(
            stopped = { reasons, cause ->
                agent.invokeMethod("stopped", mapOf("reasons" to reasons, "cause" to cause))
            },
            notifications = { visible ->
                agent.invokeMethod("notifications", mapOf("visible" to visible))
            },
        ))
        agent.setMethodCallHandler { call, result -> handleAgent(app, owner, call.method, call, result) }
        registered[engine] = Registration(owner, listOf(deviceInfo, mcp, agent))
        engine.addEngineLifecycleListener(object : FlutterEngine.EngineLifecycleListener {
            override fun onPreEngineRestart() {}
            override fun onEngineWillDestroy() { detach(engine) }
        })
    }

    private fun detach(engine: FlutterEngine) {
        val registration = registered.remove(engine) ?: return
        registration.channels.forEach { it.setMethodCallHandler(null) }
        // The Dart side dies with the engine; never keep its service.
        BackgroundAgentLease.releaseOwner(registration.owner)
    }

    /** A foreground service may only start while the app is visible or already runs one. */
    private fun mayStart(): Boolean = EngineHolder.anyResumed() || BackgroundAgentLease.running()

    private fun validText(value: String?): Boolean =
        value != null && value.isNotBlank() && value.length <= 160

    private fun startMcp(
        app: Context, owner: Any, id: String, port: Int?, result: MethodChannel.Result, texts: List<String?>,
    ) {
        if (port == null || port !in 1..65535 || texts.any { !validText(it) }) {
            result.error("invalid_arguments", "Invalid MCP foreground request", null)
            return
        }
        // Android forbids starting a foreground service from the background
        // (API 31+): the visible activity, or the running agent, is required.
        if (!mayStart()) {
            result.error("unavailable", "MCP background protection requires a visible activity", null)
            return
        }
        BackgroundAgentLease.setTexts(app,
            BackgroundAgentLease.Texts(texts[0]!!, texts[1]!!, texts[3]!!), null)
        BackgroundAgentLease.startMcp(app, owner, id, texts[2]!!) { active ->
            val visible = active && BackgroundAgentLease.notificationsVisible(app)
            if (active) BackgroundAgentLease.acknowledgedVisibility(visible)
            result.success(mapOf("active" to active, "notifications" to visible))
            // Without a visible notification Dart keeps MCP foreground-only.
            if (active && !visible) EngineHolder.resumedActivity()?.requestNotificationPermission()
        }
    }

    private fun handleAgent(
        app: Context, owner: Any, method: String, call: io.flutter.plugin.common.MethodCall,
        result: MethodChannel.Result,
    ) {
        when (method) {
            "acquire" -> {
                val reason = call.argument<String>("reason")
                if (reason == null || !reason.matches(BackgroundAgentLease.REASON) ||
                    reason == BackgroundAgentLease.MCP || reason == BackgroundAgentLease.BOOT) {
                    result.error("invalid_arguments", "Invalid background reason", null)
                    return
                }
                if (!applyTexts(app, call)) {
                    result.error("invalid_arguments", "Invalid background texts", null)
                    return
                }
                if (!mayStart()) {
                    result.success(mapOf("active" to false, "notifications" to false))
                    return
                }
                BackgroundAgentLease.acquire(app, owner, reason) { active ->
                    val visible = active && BackgroundAgentLease.notificationsVisible(app)
                    if (active) BackgroundAgentLease.acknowledgedVisibility(visible)
                    result.success(mapOf("active" to active, "notifications" to visible))
                }
            }
            "release" -> {
                val reason = call.argument<String>("reason")
                if (reason == null || !reason.matches(BackgroundAgentLease.REASON)) {
                    result.error("invalid_arguments", "Invalid background reason", null)
                    return
                }
                BackgroundAgentLease.release(owner, reason)
                result.success(null)
            }
            "texts" -> {
                if (applyTexts(app, call)) result.success(null)
                else result.error("invalid_arguments", "Invalid background texts", null)
            }
            "mirror" -> {
                val background = call.argument<Boolean>("background")
                val autoStart = call.argument<Boolean>("autoStart")
                if (background == null || autoStart == null) {
                    result.error("invalid_arguments", "Expected two booleans", null)
                    return
                }
                BackgroundSettings.mirror(app, background, autoStart)
                result.success(null)
            }
            "deviceId" -> result.success(BackgroundSettings.deviceId(app))
            "state" -> result.success(mapOf(
                "active" to BackgroundAgentLease.running(),
                "reasons" to BackgroundAgentLease.reasons(),
                "notifications" to BackgroundAgentLease.notificationsVisible(app),
            ))
            "requestNotifications" -> {
                EngineHolder.resumedActivity()?.requestNotificationPermission()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    /** Takes the texts of an `acquire` or `texts` call; false when malformed. */
    private fun applyTexts(app: Context, call: io.flutter.plugin.common.MethodCall): Boolean {
        val channelName = call.argument<String>("channelName")
        val title = call.argument<String>("title")
        val stop = call.argument<String>("stopLabel")
        if (channelName == null && title == null && stop == null) return true
        if (!validText(channelName) || !validText(title) || !validText(stop)) return false
        val raw = call.argument<Map<String, Any?>>("labels") ?: emptyMap()
        if (raw.size > 16) return false
        val labels = HashMap<String, String>()
        for ((key, value) in raw) {
            if (!key.matches(BackgroundAgentLease.REASON) || value !is String || !validText(value)) return false
            labels[key] = value
        }
        BackgroundAgentLease.setTexts(app,
            BackgroundAgentLease.Texts(channelName!!, title!!, stop!!), labels)
        return true
    }
}

/**
 * The two settings Dart mirrors for the boot receiver, which runs before any
 * Dart code (`SharedPreferences("atermius_background")`, excluded from
 * backups). Also keeps the last localized notification texts, so a boot
 * start shows them before Dart runs. Nothing secret.
 */
internal object BackgroundSettings {
    const val PREFS = "atermius_background"
    private const val KEY_BACKGROUND = "background"
    private const val KEY_AUTO_START = "auto_start"
    private const val KEY_DEVICE = "device_id"
    private const val KEY_CHANNEL = "text_channel"
    private const val KEY_TITLE = "text_title"
    private const val KEY_STOP = "text_stop"
    private const val KEY_BOOT = "text_boot"
    private const val UNKNOWN_DEVICE = "unknown"

    private fun prefs(context: Context) =
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    /**
     * This device's id for the settings: a hash of the app-scoped
     * `ANDROID_ID`, which differs on any other device (and after a factory
     * reset), so restored settings never count. Null when unavailable.
     */
    fun deviceId(context: Context): String? {
        val raw = try {
            Settings.Secure.getString(context.contentResolver, Settings.Secure.ANDROID_ID)
        } catch (_: RuntimeException) { null }
        if (raw.isNullOrBlank()) return null
        val digest = MessageDigest.getInstance("SHA-256")
            .digest("atermius-app-background-v1|android|$raw".toByteArray(Charsets.UTF_8))
        return digest.joinToString("") { "%02x".format(it) }.substring(0, 32)
    }

    fun mirror(context: Context, background: Boolean, autoStart: Boolean) {
        prefs(context).edit()
            .putBoolean(KEY_BACKGROUND, background)
            .putBoolean(KEY_AUTO_START, background && autoStart)
            .putString(KEY_DEVICE, deviceId(context) ?: UNKNOWN_DEVICE)
            .apply()
    }

    private fun sameDevice(context: Context): Boolean {
        val stored = prefs(context).getString(KEY_DEVICE, null) ?: return false
        return stored == (deviceId(context) ?: UNKNOWN_DEVICE)
    }

    fun background(context: Context): Boolean =
        prefs(context).getBoolean(KEY_BACKGROUND, false) && sameDevice(context)

    fun autoStart(context: Context): Boolean =
        background(context) && prefs(context).getBoolean(KEY_AUTO_START, false)

    fun saveTexts(context: Context, texts: BackgroundAgentLease.Texts, boot: String?) {
        val editor = prefs(context).edit()
            .putString(KEY_CHANNEL, texts.channelName)
            .putString(KEY_TITLE, texts.title)
            .putString(KEY_STOP, texts.stop)
        if (boot != null) editor.putString(KEY_BOOT, boot)
        editor.apply()
    }

    fun texts(context: Context): BackgroundAgentLease.Texts {
        val stored = prefs(context)
        return BackgroundAgentLease.Texts(
            stored.getString(KEY_CHANNEL, null) ?: "Background service",
            stored.getString(KEY_TITLE, null) ?: "Atermius is running in the background",
            stored.getString(KEY_STOP, null) ?: "Stop",
        )
    }

    fun bootLabel(context: Context): String =
        prefs(context).getString(KEY_BOOT, null) ?: "Starting"
}
