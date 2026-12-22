package dev.filetransferplus.file_transfer_plus

import android.content.Context
import android.net.wifi.WifiManager
import android.os.Build
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    // Many devices drop incoming UDP broadcasts unless this lock is held.
    private val multicastLock by lazy {
        val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
        wifi.createMulticastLock("FileTransferPlus:discovery").apply {
            setReferenceCounted(false)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "filetransferplus/platform",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                // The name set by the user, e.g. "Anna's Pixel".
                "deviceName" -> result.success(
                    Settings.Global.getString(contentResolver, Settings.Global.DEVICE_NAME)
                        ?: Build.MODEL
                )
                else -> result.notImplemented()
            }
        }
    }

    override fun onStart() {
        super.onStart()
        multicastLock.acquire()
    }

    override fun onStop() {
        multicastLock.release()
        super.onStop()
    }
}
