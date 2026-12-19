package com.aicove.system_proxy

import android.content.Context
import android.net.ConnectivityManager
import android.os.Build
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodChannel

/** Automatically registered even when WorkManager starts without an Activity. */
class SystemProxyPlugin : FlutterPlugin {
    private var channel: MethodChannel? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "com.example.aicove_flutter/system_proxy")
            .apply {
                setMethodCallHandler { call, result ->
                    when (call.method) {
                        "getSystemProxy" -> result.success(querySystemProxy(context))
                        else -> result.notImplemented()
                    }
                }
            }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
    }

    private fun querySystemProxy(context: Context): Map<String, Any?> {
        val fromConnectivity = queryConnectivityProxy(context)
        if (fromConnectivity != null) return fromConnectivity
        return querySystemPropertyProxy()
    }

    private fun queryConnectivityProxy(context: Context): Map<String, Any?>? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
            return null
        }

        return try {
            val manager = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                ?: return null
            val info = manager.defaultProxy ?: return null

            val host = info.host?.trim().orEmpty()
            val port = info.port
            val exclusionList = info.exclusionList?.joinToString(",") ?: ""
            val pacUrl = info.pacFileUrl?.toString().orEmpty()

            val enabled = host.isNotEmpty() && port > 0
            mapOf(
                "enabled" to enabled,
                "host" to if (host.isNotEmpty()) host else null,
                "port" to if (port > 0) port else null,
                "exclusionList" to exclusionList,
                "pacUrl" to pacUrl,
            )
        } catch (_: Throwable) {
            null
        }
    }

    private fun querySystemPropertyProxy(): Map<String, Any?> {
        val host = (System.getProperty("http.proxyHost")
            ?: System.getProperty("https.proxyHost")
            ?: "").trim()

        val portString = (System.getProperty("http.proxyPort")
            ?: System.getProperty("https.proxyPort")
            ?: "").trim()
        val port = portString.toIntOrNull()

        val exclusionList = (System.getProperty("http.nonProxyHosts")
            ?: System.getProperty("https.nonProxyHosts")
            ?: "").trim()

        val enabled = host.isNotEmpty() && (port ?: -1) > 0
        return mapOf(
            "enabled" to enabled,
            "host" to if (host.isNotEmpty()) host else null,
            "port" to port,
            "exclusionList" to exclusionList,
            "pacUrl" to "",
        )
    }
}
