package com.ourlock.app

import android.content.Intent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

/**
 * Hosts the Flutter UI and the three platform bridges (BLE, vault,
 * system). All of them use only Android framework APIs; there are no
 * third-party plugins and no native crypto library — lock crypto is
 * portable Dart.
 */
class MainActivity : FlutterActivity() {
    private var ble: BleBridge? = null
    private var vault: VaultBridge? = null
    private var system: SystemBridge? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        ble = BleBridge(this, messenger)
        vault = VaultBridge(applicationContext, messenger)
        system = SystemBridge(this, messenger)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        ble?.dispose()
        vault?.dispose()
        system?.dispose()
        ble = null; vault = null; system = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        ble?.onPermissionResult(requestCode)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        ble?.onActivityResult(requestCode, resultCode)
        system?.onActivityResult(requestCode, resultCode)
    }

    override fun onPause() {
        // Reader mode only works while the activity is in front.
        system?.onPause()
        super.onPause()
    }
}
