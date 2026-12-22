package dev.filetransferplus.file_transfer_plus

import android.content.Context
import android.net.wifi.WifiManager
import io.flutter.embedding.android.FlutterActivity

class MainActivity : FlutterActivity() {
    // Many devices drop incoming UDP broadcasts unless this lock is held.
    private val multicastLock by lazy {
        val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
        wifi.createMulticastLock("FileTransferPlus:discovery").apply {
            setReferenceCounted(false)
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
