package com.tayseer.tandem

import android.os.Build
import android.util.Base64
import android.util.Log
import org.json.JSONObject
import java.io.DataInputStream
import java.io.DataOutputStream
import java.net.Socket
import java.util.concurrent.CompletableFuture
import java.util.concurrent.PriorityBlockingQueue
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import javax.crypto.Cipher
import kotlin.concurrent.thread

const val T_JSON = 0
const val T_VIDEO = 1
const val T_AUDIO = 2
const val T_FILE = 3
const val T_CALL = 4

/** Best effort: Android may refuse it. */
fun urgent() { runCatching { android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_URGENT_AUDIO) } }

fun json(type: String, vararg kv: Pair<String, Any?>) = JSONObject().put("t", type).apply { kv.forEach { put(it.first, it.second) } }
private fun b64(b: ByteArray) = Base64.encodeToString(b, Base64.NO_WRAP)
private fun JSONObject.bytes(k: String) = Base64.decode(getString(k), Base64.NO_WRAP)

/** One encrypted connection from a Mac. */
class Link(private val socket: Socket, private val store: Store) {
    private class Out(val prio: Int, val seq: Long, val type: Int, val data: ByteArray) : Comparable<Out> {
        override fun compareTo(other: Out) = compareValuesBy(this, other, { it.prio }, { it.seq })
    }

    var macId = ""; private set
    var macName = ""; private set
    @Volatile var open = false; private set

    private val input = DataInputStream(socket.getInputStream().buffered(1 shl 16))
    private val output = DataOutputStream(socket.getOutputStream().buffered(1 shl 16))
    private val queue = PriorityBlockingQueue<Out>()
    private val seq = AtomicLong()
    private val bulk = Semaphore(16)               // file chunks in flight
    private val mediaBytes = AtomicInteger()
    private lateinit var seal: Sealer
    private lateinit var unseal: Sealer

    // ---- handshake -------------------------------------------------------

    private fun writePlain(o: JSONObject) {
        val b = o.toString().toByteArray()
        output.writeInt(b.size); output.write(b); output.flush()
    }

    private fun readFrame(max: Int): ByteArray {
        val n = input.readInt()
        require(n in 1..max) { "bad frame length $n" }
        return ByteArray(n).also { input.readFully(it) }
    }

    /** Runs the whole life of the connection on the calling thread. */
    fun run() {
        try {
            socket.tcpNoDelay = true
            socket.soTimeout = 10_000
            val hello = JSONObject(String(readFrame(4096)))
            val ok = when (hello.getString("t")) {
                "pair" -> pair(hello)
                "session" -> session(hello)
                else -> false
            }
            if (!ok) return
            open = true
            thread(name = "link-writer") { writeLoop() }
            Hub.onOpen(this)
            socket.soTimeout = 20_000              // the Mac pings every 5 s
            while (true) {
                val f = unseal.run(readFrame(4 shl 20))
                val body = f.copyOfRange(1, f.size)
                if (f[0].toInt() == T_JSON) {
                    val m = JSONObject(String(body))
                    if (m.getString("t") == "ping") send(json("pong"))
                    else runCatching { Hub.onMessage(this, m) }.onFailure { Log.w("Tandem", "message ${m.optString("t")}", it) }
                } else if (f[0].toInt() == T_FILE) Hub.files.chunk(this, body)
                else if (f[0].toInt() == T_CALL) Voice.fromMac(this, body)
            }
        } catch (e: Exception) {
            Log.i("Tandem", "link ended: $e")
        } finally {
            close()
        }
    }

    private fun transcript(macPub: ByteArray, macNonce: ByteArray, pub: ByteArray, nonce: ByteArray) =
        Crypto.sha256(macPub, macNonce, pub, nonce, macId.toByteArray(), store.id.toByteArray())

    private fun startKeys(shared: ByteArray, pairKey: ByteArray, th: ByteArray) {
        unseal = Sealer(Crypto.hkdf(shared, pairKey, "tandem m2p".toByteArray() + th), Cipher.DECRYPT_MODE)
        seal = Sealer(Crypto.hkdf(shared, pairKey, "tandem p2m".toByteArray() + th), Cipher.ENCRYPT_MODE)
    }

    private fun pair(hello: JSONObject): Boolean {
        if (!Hub.takePairingSlot()) { writePlain(json("no", "why" to "closed")); return false }
        try {
            macId = hello.getString("id").take(64); macName = hello.getString("name").take(60)
            val kp = Crypto.newKeyPair(); val pub = Crypto.encodePublic(kp.public); val nonce = Crypto.random(32)
            writePlain(json("pair", "id" to store.id, "name" to store.deviceName, "pub" to b64(pub), "nonce" to b64(nonce)))
            // The Mac committed to its key before seeing ours, so nobody can search for a matching code.
            val reveal = JSONObject(String(readFrame(4096)))
            val macPub = reveal.bytes("pub"); val macNonce = reveal.bytes("nonce")
            require(java.security.MessageDigest.isEqual(Crypto.sha256(macPub, macNonce), hello.bytes("commit"))) { "commitment mismatch" }
            val shared = Crypto.agree(kp, macPub)
            val th = transcript(macPub, macNonce, pub, nonce)
            val key = Crypto.hkdf(shared, th, "tandem pair".toByteArray())
            startKeys(shared, key, th)

            val answer = CompletableFuture<Boolean>()
            Hub.showPairing(PairPrompt(macName, Crypto.code(shared, th)) { yes -> answer.complete(yes) })
            val told = CompletableFuture<Boolean>()
            answer.whenComplete { yes, _ ->
                // Off the UI thread: tell the Mac, or drop the socket so the read below ends.
                thread {
                    if (yes == true) told.complete(runCatching { writeSealed(T_JSON, json("pairOk").toString().toByteArray()) }.isSuccess)
                    else { told.complete(false); socket.close() }
                }
            }
            socket.soTimeout = 120_000
            val f = unseal.run(readFrame(4096))
            require(f[0].toInt() == T_JSON && JSONObject(String(f, 1, f.size - 1)).getString("t") == "pairOk") { "Mac said no" }
            if (!told.get(120, TimeUnit.SECONDS)) return false
            store.save(macId, macName, key)
            return true
        } finally {
            Hub.showPairing(null)
        }
    }

    private fun session(hello: JSONObject): Boolean {
        macId = hello.getString("id")
        val key = store.key(macId)
        if (key == null) { writePlain(json("no", "why" to "unpaired")); return false }
        macName = store.macs().first { it.id == macId }.name
        val kp = Crypto.newKeyPair(); val pub = Crypto.encodePublic(kp.public); val nonce = Crypto.random(32)
        val macPub = hello.bytes("pub"); val macNonce = hello.bytes("nonce")
        val th = transcript(macPub, macNonce, pub, nonce)
        writePlain(json("session", "id" to store.id, "name" to store.deviceName, "pub" to b64(pub), "nonce" to b64(nonce),
            "mac" to b64(Crypto.hmac(key, "phone".toByteArray() + th))))
        val proof = JSONObject(String(readFrame(4096))).bytes("mac")
        require(java.security.MessageDigest.isEqual(proof, Crypto.hmac(key, "mac".toByteArray() + th))) { "bad proof" }
        startKeys(Crypto.agree(kp, macPub), key, th)
        return true
    }

    // ---- sending ---------------------------------------------------------

    private fun writeSealed(type: Int, data: ByteArray) = synchronized(output) {
        val c = seal.run(byteArrayOf(type.toByte()), data)
        output.writeInt(c.size); output.write(c); output.flush()
    }

    private fun writeLoop() {
        urgent()
        try {
            while (open) {
                val o = queue.poll(1, TimeUnit.SECONDS) ?: continue
                writeSealed(o.type, o.data)
                if (o.type == T_FILE) bulk.release()
                if (o.type == T_VIDEO) mediaBytes.addAndGet(-o.data.size)
            }
        } catch (e: Exception) { close() }
    }

    private fun put(prio: Int, type: Int, data: ByteArray) { if (open) queue.put(Out(prio, seq.getAndIncrement(), type, data)) }

    fun send(o: JSONObject) = put(0, T_JSON, o.toString().toByteArray())
    /** For "file finished", which must not overtake the file's own chunks. */
    fun sendAfterFiles(o: JSONObject) = put(2, T_JSON, o.toString().toByteArray())
    fun audio(b: ByteArray) = put(1, T_AUDIO, b)
    fun call(b: ByteArray) = put(0, T_CALL, b)
    fun video(b: ByteArray) { mediaBytes.addAndGet(b.size); put(1, T_VIDEO, b) }
    /** Marks this connection as voice for the Wi-Fi router. */
    fun hurry(on: Boolean) { runCatching { socket.trafficClass = if (on) 0xB8 else 0 } }
    val videoBacklog get() = mediaBytes.get()

    /** Blocks while the network is behind. False when the link has closed. */
    fun fileChunk(b: ByteArray): Boolean {
        while (open) if (bulk.tryAcquire(1, TimeUnit.SECONDS)) { put(2, T_FILE, b); return true }
        return false
    }

    fun close() {
        val was = open
        open = false
        runCatching { socket.close() }
        if (was) Hub.onClose(this)
    }

    companion object { val model: String get() = "${Build.MANUFACTURER.replaceFirstChar { it.uppercase() }} ${Build.MODEL}" }
}
