package com.example.aicove_flutter

import android.content.Intent
import android.content.ActivityNotFoundException
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.view.WindowManager
import java.io.File
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var keepAliveChannel: MethodChannel? = null
    private var displayRateChannel: MethodChannel? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val params = window.attributes
            params.layoutInDisplayCutoutMode =
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
            window.attributes = params
        }
    }

    private fun applyHighRefreshRate(enabled: Boolean) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        @Suppress("DEPRECATION")
        val currentDisplay = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            display
        } else {
            windowManager.defaultDisplay
        }
        val highestMode = currentDisplay?.supportedModes?.maxByOrNull { it.refreshRate }
            ?: return
        if (highestMode.refreshRate <= 65f) return

        val targetModeId = if (enabled) highestMode.modeId else 0
        val params = window.attributes
        if (params.preferredDisplayModeId != targetModeId) {
            params.preferredDisplayModeId = targetModeId
            window.attributes = params
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        displayRateChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "aicove/display_rate")
            .apply {
                setMethodCallHandler { call, result ->
                    if (call.method != "setHighRefreshRate") {
                        return@setMethodCallHandler result.notImplemented()
                    }
                    val enabled = call.argument<Boolean>("enabled")
                        ?: return@setMethodCallHandler result.error("bad_args", "enabled", null)
                    applyHighRefreshRate(enabled)
                    result.success(null)
                }
            }

        // 只读自身构建/运行身份，无导出组件、无新系统权限。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.example.aicove_flutter/diagnostic_identity")
            .setMethodCallHandler { call, result ->
                if (call.method == "read") {
                    result.success(mapOf(
                        "buildId" to BuildConfig.DIAGNOSTIC_BUILD_ID,
                        "buildType" to BuildConfig.BUILD_TYPE,
                        "versionName" to BuildConfig.VERSION_NAME,
                        "versionCode" to BuildConfig.VERSION_CODE,
                        "deviceModel" to Build.MODEL,
                        "androidApi" to Build.VERSION.SDK_INT,
                        "identityScope" to "android_source_snapshot_no_hot_reload"
                    ))
                } else if (call.method == "publishAccessToken") {
                    DiagnosticTokenProvider.token = call.arguments as? String
                    result.success(null)
                } else result.notImplemented()
            }

        // 设备显示名：系统“关于手机”里的设备名，读不到时用厂商+型号；无需权限。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "aicove/device_name")
            .setMethodCallHandler { call, result ->
                if (call.method != "read") return@setMethodCallHandler result.notImplemented()
                val named = Settings.Global.getString(contentResolver, "device_name")
                result.success(
                    named?.takeIf { it.isNotBlank() }
                        ?: "${Build.MANUFACTURER.replaceFirstChar { it.uppercase() }} ${Build.MODEL}"
                )
            }

        // 空间文件用系统默认应用查看；路径只来自应用缓存里的副本。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "aicove/open_file")
            .setMethodCallHandler { call, result ->
                if (call.method != "open") return@setMethodCallHandler result.notImplemented()
                val path = call.argument<String>("path")
                    ?: return@setMethodCallHandler result.error("bad_args", "path", null)
                val uri = FileProvider.getUriForFile(this, "$packageName.workspace_files", File(path))
                val intent = Intent(Intent.ACTION_VIEW)
                    .setDataAndType(uri, call.argument<String>("mime") ?: "*/*")
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                try {
                    startActivity(intent)
                    result.success(true)
                } catch (e: ActivityNotFoundException) {
                    result.success(false)
                }
            }

        val channel = KeepAliveConfig.createChannel(this, flutterEngine.dartExecutor.binaryMessenger)
        keepAliveChannel = channel
        ProactiveAlarmScheduler.attachMainChannel(applicationContext, channel)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        keepAliveChannel?.let { channel ->
            ProactiveAlarmScheduler.detachMainChannel(applicationContext, channel)
            channel.setMethodCallHandler(null)
        }
        keepAliveChannel = null
        displayRateChannel?.setMethodCallHandler(null)
        displayRateChannel = null
        applyHighRefreshRate(false)
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
