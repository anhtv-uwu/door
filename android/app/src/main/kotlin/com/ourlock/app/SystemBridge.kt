package com.ourlock.app

import android.Manifest
import android.app.Activity
import android.app.KeyguardManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.hardware.biometrics.BiometricManager
import android.hardware.biometrics.BiometricPrompt
import android.net.Uri
import android.nfc.NfcAdapter
import android.os.Build
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Channel "ourlock/system":
 *   share {text, subject?}                -> Boolean (system share sheet opened)
 *   authenticate {title, reason}          -> "success" | "cancelled" | "failed" | "unavailable"
 *   openAppSettings / openBluetoothSettings / openLocationSettings -> Boolean
 *   nfcState                              -> "on" | "off" | "unsupported"
 *   nfcReadUid                            -> String? (hex UID of the next card, null if cancelled)
 *   nfcCancel
 *   appInfo                               -> {version, build, internet, platform, osVersion}
 */
class SystemBridge(private val activity: Activity, messenger: BinaryMessenger) : MethodChannel.MethodCallHandler {
    companion object {
        private const val REQ_CONFIRM = 4201
    }

    private val channel = MethodChannel(messenger, "ourlock/system")
    private val main = Handler(Looper.getMainLooper())
    private var pendingAuth: MethodChannel.Result? = null
    private var authCancel: CancellationSignal? = null
    private var pendingNfc: MethodChannel.Result? = null

    init {
        channel.setMethodCallHandler(this)
    }

    fun dispose() {
        stopNfc()
        authCancel?.cancel()
        channel.setMethodCallHandler(null)
    }

    fun onPause() {
        stopNfc()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "share" -> share(call.argument<String>("text") ?: "", call.argument<String>("subject"), result)
                "authenticate" -> authenticate(
                    call.argument<String>("title") ?: "OurLock",
                    call.argument<String>("reason") ?: "",
                    result,
                )
                "openAppSettings" -> open(
                    Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", activity.packageName, null)),
                    result,
                )
                "openBluetoothSettings" -> open(Intent(Settings.ACTION_BLUETOOTH_SETTINGS), result)
                "openLocationSettings" -> open(Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS), result)
                "nfcState" -> result.success(nfcState())
                "nfcReadUid" -> nfcRead(result)
                "nfcCancel" -> { stopNfc(); result.success(null) }
                "appInfo" -> result.success(appInfo())
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            result.error("system", e.message ?: e.javaClass.simpleName, null)
        }
    }

    private fun open(intent: Intent, result: MethodChannel.Result) {
        try {
            activity.startActivity(intent)
            result.success(true)
        } catch (_: Exception) {
            result.success(false)
        }
    }

    private fun share(text: String, subject: String?, result: MethodChannel.Result) {
        val send = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text)
        if (subject != null) send.putExtra(Intent.EXTRA_SUBJECT, subject)
        open(Intent.createChooser(send, subject), result)
    }

    // ------------------------------------------------------ authentication

    private fun authenticate(title: String, reason: String, result: MethodChannel.Result) {
        if (pendingAuth != null) { result.success("failed"); return }
        val keyguard = activity.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
        if (!keyguard.isDeviceSecure) { result.success("unavailable"); return }
        pendingAuth = result
        if (Build.VERSION.SDK_INT >= 29) {
            val builder = BiometricPrompt.Builder(activity).setTitle(title)
            if (reason.isNotEmpty()) builder.setSubtitle(reason)
            if (Build.VERSION.SDK_INT >= 30) {
                builder.setAllowedAuthenticators(
                    BiometricManager.Authenticators.BIOMETRIC_WEAK or BiometricManager.Authenticators.DEVICE_CREDENTIAL,
                )
            } else {
                @Suppress("DEPRECATION")
                builder.setDeviceCredentialAllowed(true)
            }
            val cancel = CancellationSignal()
            authCancel = cancel
            builder.build().authenticate(cancel, activity.mainExecutor, object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(r: BiometricPrompt.AuthenticationResult) = finishAuth("success")
                override fun onAuthenticationError(code: Int, message: CharSequence) = finishAuth(
                    if (code == BiometricPrompt.BIOMETRIC_ERROR_USER_CANCELED ||
                        code == BiometricPrompt.BIOMETRIC_ERROR_CANCELED
                    ) "cancelled" else "failed",
                )
            })
        } else {
            // Android 8–9: the system screen-lock confirmation.
            @Suppress("DEPRECATION")
            val intent = keyguard.createConfirmDeviceCredentialIntent(title, reason)
            if (intent == null) { finishAuth("unavailable"); return }
            activity.startActivityForResult(intent, REQ_CONFIRM)
        }
    }

    private fun finishAuth(outcome: String) {
        authCancel = null
        val r = pendingAuth ?: return
        pendingAuth = null
        r.success(outcome)
    }

    fun onActivityResult(requestCode: Int, resultCode: Int) {
        if (requestCode == REQ_CONFIRM) finishAuth(if (resultCode == Activity.RESULT_OK) "success" else "cancelled")
    }

    // ------------------------------------------------------------------ NFC

    private fun nfcState(): String {
        val nfc = NfcAdapter.getDefaultAdapter(activity) ?: return "unsupported"
        return if (nfc.isEnabled) "on" else "off"
    }

    private fun nfcRead(result: MethodChannel.Result) {
        val nfc = NfcAdapter.getDefaultAdapter(activity)
        if (nfc == null || !nfc.isEnabled) { result.success(null); return }
        stopNfc()
        pendingNfc = result
        val flags = NfcAdapter.FLAG_READER_NFC_A or NfcAdapter.FLAG_READER_NFC_B or
            NfcAdapter.FLAG_READER_NFC_F or NfcAdapter.FLAG_READER_NFC_V or
            NfcAdapter.FLAG_READER_SKIP_NDEF_CHECK
        nfc.enableReaderMode(activity, { tag ->
            val uid = tag.id?.joinToString("") { String.format("%02x", it.toInt() and 0xff) }
            main.post {
                val r = pendingNfc
                pendingNfc = null
                disableReader()
                r?.success(uid)
            }
        }, flags, null)
    }

    private fun stopNfc() {
        val r = pendingNfc
        pendingNfc = null
        disableReader()
        r?.success(null)
    }

    private fun disableReader() {
        try {
            NfcAdapter.getDefaultAdapter(activity)?.disableReaderMode(activity)
        } catch (_: Exception) {
        }
    }

    // ------------------------------------------------------------- app info

    private fun appInfo(): Map<String, Any?> {
        val pm = activity.packageManager
        val info = if (Build.VERSION.SDK_INT >= 33) {
            pm.getPackageInfo(activity.packageName, PackageManager.PackageInfoFlags.of(PackageManager.GET_PERMISSIONS.toLong()))
        } else {
            @Suppress("DEPRECATION")
            pm.getPackageInfo(activity.packageName, PackageManager.GET_PERMISSIONS)
        }
        val permissions = info.requestedPermissions?.toList() ?: emptyList()
        val build = if (Build.VERSION.SDK_INT >= 28) info.longVersionCode else {
            @Suppress("DEPRECATION")
            info.versionCode.toLong()
        }
        return mapOf(
            "version" to info.versionName,
            "build" to build,
            "internet" to permissions.contains(Manifest.permission.INTERNET),
            "platform" to "android",
            "osVersion" to Build.VERSION.RELEASE,
        )
    }
}
