package com.nexus.android.data

import android.content.Context
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.io.File
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Секреты (пароли, фразы ключей, закрытые ключи SSH). Шифруются AES-256-GCM, ключ лежит в Android Keystore
 * (StrongBox, если есть) и не покидает устройство. Файлы с шифртекстом лежат в приватном каталоге приложения.
 * Резервное копирование Android отключено, так что в облако ничего не попадает.
 */
class Secrets(ctx: Context) {
    private val dir = File(DataDir.root(ctx), "secrets").apply { mkdirs() }

    private fun key(): SecretKey {
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (ks.getKey(ALIAS, null) as? SecretKey)?.let { return it }
        fun gen(strongBox: Boolean): SecretKey {
            val b = KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
            if (strongBox && Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) b.setIsStrongBoxBacked(true)
            return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply { init(b.build()) }.generateKey()
        }
        return try { gen(true) } catch (e: Exception) { gen(false) }
    }

    private fun file(account: String) = File(dir, account.replace(Regex("[^A-Za-z0-9._-]"), "_") + ".bin")

    fun get(account: String): String? {
        val f = file(account)
        if (!f.exists()) return null
        return try { open(f.readBytes()) } catch (e: Exception) { null }
    }

    /** Расшифровывает то, что создал [seal]; бросает исключение, если данные чужие или испорчены. */
    fun open(all: ByteArray): String {
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, all.copyOfRange(0, 12)))
        return String(c.doFinal(all, 12, all.size - 12), Charsets.UTF_8)
    }

    fun seal(value: String): ByteArray {
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, key())
        val enc = c.doFinal(value.toByteArray(Charsets.UTF_8))
        return c.iv + enc
    }

    fun set(account: String, value: String) {
        val tmp = File(file(account).path + ".tmp")
        tmp.writeBytes(seal(value))
        tmp.renameTo(file(account))
    }

    fun delete(account: String) { file(account).delete() }
    fun has(account: String) = file(account).exists()

    companion object {
        private const val ALIAS = "nexus.secrets.v1"
        fun password(id: String) = "$id.password"
        fun passphrase(id: String) = "$id.passphrase"
        fun privateKey(id: String) = "$id.key"
    }
}
