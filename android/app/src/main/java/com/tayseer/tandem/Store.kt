package com.tayseer.tandem

import android.content.Context
import android.os.Build
import android.provider.Settings
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import org.json.JSONObject
import java.security.KeyStore
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

data class PairedMac(val id: String, val name: String)

/** Paired Macs. Pair keys are wrapped with a key that never leaves the Android Keystore. */
class Store(private val ctx: Context) {
    val prefs = ctx.getSharedPreferences("tandem", Context.MODE_PRIVATE)

    val id: String by lazy {
        prefs.getString("id", null) ?: UUID.randomUUID().toString().also { prefs.edit().putString("id", it).apply() }
    }

    val deviceName: String
        get() = Settings.Global.getString(ctx.contentResolver, "device_name")?.takeIf { it.isNotBlank() } ?: Build.MODEL

    private fun wrapKey(): SecretKey {
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (ks.getKey("tandem", null) as? SecretKey)?.let { return it }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder("tandem", KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).setKeySize(256).build())
            generateKey()
        }
    }

    private fun all() = JSONObject(prefs.getString("macs", "{}")!!)

    fun macs(): List<PairedMac> = all().let { o -> o.keys().asSequence().map { PairedMac(it, o.getJSONObject(it).getString("name")) }.toList() }

    @Synchronized fun save(id: String, name: String, key: ByteArray) {
        val c = Cipher.getInstance("AES/GCM/NoPadding").apply { init(Cipher.ENCRYPT_MODE, wrapKey()) }
        val box = Base64.encodeToString(c.iv + c.doFinal(key), Base64.NO_WRAP)
        prefs.edit().putString("macs", all().put(id, JSONObject().put("name", name).put("key", box)).toString()).commit()
    }

    fun key(id: String): ByteArray? = runCatching {
        val raw = Base64.decode(all().getJSONObject(id).getString("key"), Base64.NO_WRAP)
        Cipher.getInstance("AES/GCM/NoPadding").run {
            init(Cipher.DECRYPT_MODE, wrapKey(), GCMParameterSpec(128, raw, 0, 12)); doFinal(raw, 12, raw.size - 12)
        }
    }.getOrNull()

    @Synchronized fun forget(id: String) {
        prefs.edit().putString("macs", all().apply { remove(id) }.toString()).commit()
    }
}
