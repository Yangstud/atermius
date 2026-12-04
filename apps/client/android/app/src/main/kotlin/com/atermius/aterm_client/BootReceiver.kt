package com.atermius.aterm_client

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * Auto Start on Android: after the device boots, and only when this device
 * turned on both Background Service and Auto Start (as mirrored by Dart into
 * `SharedPreferences("atermius_background")` with this device's id), starts
 * the background agent with the `boot` reason. The agent then runs the
 * cached Flutter engine with `main(['--background'])`; Dart unlocks the
 * workspace through the remembered key (or stays locked and offline) and
 * acquires what it needs. Without any reason after a minute the service
 * stops itself.
 *
 * BOOT_COMPLETED is a protected broadcast: only the system sends it.
 */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_BOOT_COMPLETED) return
        if (!BackgroundSettings.autoStart(context)) return
        BackgroundAgentLease.acquireBoot(context.applicationContext)
    }
}
