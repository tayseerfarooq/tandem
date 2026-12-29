package com.tayseer.tandem

import java.math.BigInteger
import java.security.*
import java.security.interfaces.ECPublicKey
import java.security.spec.*
import javax.crypto.Cipher
import javax.crypto.KeyAgreement
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** P-256 ECDH + HKDF-SHA256 + AES-256-GCM. Mirrors Crypto.swift on the Mac byte for byte. */
object Crypto {
    private val rng = SecureRandom()

    fun random(n: Int) = ByteArray(n).also { rng.nextBytes(it) }

    fun newKeyPair(): KeyPair = KeyPairGenerator.getInstance("EC").run {
        initialize(ECGenParameterSpec("secp256r1")); generateKeyPair()
    }

    private fun BigInteger.fixed32(): ByteArray {
        val raw = toByteArray()
        return if (raw.size >= 32) raw.copyOfRange(raw.size - 32, raw.size) else ByteArray(32 - raw.size) + raw
    }

    /** Uncompressed point: 04 || X || Y */
    fun encodePublic(k: PublicKey): ByteArray =
        (k as ECPublicKey).w.let { byteArrayOf(4) + it.affineX.fixed32() + it.affineY.fixed32() }

    fun decodePublic(b: ByteArray, like: KeyPair): PublicKey {
        require(b.size == 65 && b[0] == 4.toByte()) { "bad public key" }
        val x = BigInteger(1, b.copyOfRange(1, 33))
        val y = BigInteger(1, b.copyOfRange(33, 65))
        val spec = (like.public as ECPublicKey).params
        // Reject points that are not on the curve before doing any maths with our private key.
        val p = (spec.curve.field as ECFieldFp).p
        require(x < p && y < p) { "bad point" }
        val rhs = x.pow(3).add(spec.curve.a.multiply(x)).add(spec.curve.b).mod(p)
        require(y.multiply(y).mod(p) == rhs) { "point not on curve" }
        return KeyFactory.getInstance("EC").generatePublic(ECPublicKeySpec(ECPoint(x, y), spec))
    }

    fun agree(mine: KeyPair, theirs: ByteArray): ByteArray = KeyAgreement.getInstance("ECDH").run {
        init(mine.private); doPhase(decodePublic(theirs, mine), true); generateSecret()
    }

    fun sha256(vararg parts: ByteArray): ByteArray =
        MessageDigest.getInstance("SHA-256").run { parts.forEach { update(it) }; digest() }

    fun hmac(key: ByteArray, data: ByteArray): ByteArray = Mac.getInstance("HmacSHA256").run {
        init(SecretKeySpec(key, "HmacSHA256")); doFinal(data)
    }

    /** One-block HKDF, enough for 32 bytes. */
    fun hkdf(secret: ByteArray, salt: ByteArray, info: ByteArray): ByteArray =
        hmac(hmac(salt, secret), info + byteArrayOf(1))

    /** Six digits both screens show, so the user can spot a device in the middle. */
    fun code(shared: ByteArray, transcript: ByteArray): String {
        val h = hkdf(shared, transcript, "tandem code".toByteArray())
        val n = BigInteger(1, h.copyOfRange(0, 8)).mod(BigInteger.valueOf(1_000_000)).toInt()
        return "%06d".format(java.util.Locale.ROOT, n)
    }
}

/** One direction of the encrypted stream. The nonce is a counter, so replays and reordering fail. */
class Sealer(key: ByteArray, private val mode: Int) {
    private val k = SecretKeySpec(key, "AES")
    private var n = 0L
    private val cipher = Cipher.getInstance("AES/GCM/NoPadding")

    fun run(vararg parts: ByteArray): ByteArray {
        val iv = ByteArray(12)
        for (i in 0 until 8) iv[11 - i] = (n ushr (8 * i)).toByte()
        n++
        cipher.init(mode, k, GCMParameterSpec(128, iv))
        val out = ByteArray(cipher.getOutputSize(parts.sumOf { it.size }))
        var at = 0
        for (p in parts.dropLast(1)) at += cipher.update(p, 0, p.size, out, at)
        val last = parts.last()
        at += cipher.doFinal(last, 0, last.size, out, at)
        return if (at == out.size) out else out.copyOf(at)
    }
}
