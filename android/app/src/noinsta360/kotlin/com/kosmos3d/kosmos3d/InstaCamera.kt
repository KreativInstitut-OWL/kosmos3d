package com.kosmos3d.kosmos3d

import android.app.Activity
import io.flutter.plugin.common.MethodChannel

/** Build without the Insta360 SDK (see android/app/build.gradle.kts). */
class InstaCamera(@Suppress("UNUSED_PARAMETER") activity: Activity, channel: MethodChannel) {
    init {
        channel.setMethodCallHandler { call, result ->
            if (call.method == "available") result.success(false) else result.notImplemented()
        }
    }

    fun close() {}
}
