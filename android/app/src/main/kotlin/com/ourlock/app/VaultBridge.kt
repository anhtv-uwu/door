package com.ourlock.app

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Channel "ourlock/vault": encrypted storage for lock keys and app data.
 *
 * Each value is sealed with AES-256-GCM under a non-exportable Android
 * Keystore key (bound to its name as associated data) and kept in
 * app-private SharedPreferences. Copying the files to another phone gives
 * nothing usable: the key never leaves this phone's Keystore.
 *
 *   read {key} -> String?     write {key, value}     delete {key}
 */
class VaultBridge(private val context: Context, messenger: BinaryMessenger) : MethodChannel.MethodCallHandler {
    companion object {
        private const val ALIAS = "ourlock.vault.v1"
        private const val PREFS = "vault"
    }

    private val channel = MethodChannel(messenger, "ourlock/vault")
    private val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    init {
        channel.setMethodCallHandler(this)
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "read" -> result.success(read(name(call)))
                "write" -> {
                    write(name(call), call.argument<String>("value") ?: throw IllegalArgumentException("missing value"))
                    result.success(null)
                }
                "delete" -> {
                    check(prefs.edit().remove(name(call)).commit()) { "could not delete" }
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (t: Throwable) {
            result.error("vault", t.message ?: t.javaClass.simpleName, null)
        }
    }

    private fun name(call: MethodCall) = call.argument<String>("key") ?: throw IllegalArgumentException("missing key")

    private fun secretKey(): SecretKey {
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (ks.getKey(ALIAS, null) as? SecretKey)?.let { return it }
        val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        gen.init(
            KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build(),
        )
        return gen.generateKey()
    }

    private fun write(name: String, value: String) {
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, secretKey())
        c.updateAAD(name.toByteArray(Charsets.UTF_8))
        val sealed = c.iv + c.doFinal(value.toByteArray(Charsets.UTF_8))
        check(prefs.edit().putString(name, Base64.encodeToString(sealed, Base64.NO_WRAP)).commit()) {
            "could not save"
        }
    }

    private fun read(name: String): String? {
        val stored = prefs.getString(name, null) ?: return null
        val sealed = Base64.decode(stored, Base64.NO_WRAP)
        require(sealed.size > 12 + 16) { "stored value is truncated" }
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, secretKey(), GCMParameterSpec(128, sealed, 0, 12))
        c.updateAAD(name.toByteArray(Charsets.UTF_8))
        return String(c.doFinal(sealed, 12, sealed.size - 12), Charsets.UTF_8)
    }
}
