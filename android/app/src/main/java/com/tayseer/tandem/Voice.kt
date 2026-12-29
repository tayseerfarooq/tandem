package com.tayseer.tandem

import android.util.Log
import org.json.JSONObject
import java.io.File
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import kotlin.concurrent.thread

/** Call sound: passes it between the paired Mac and [CallHelper]. */
object Voice {
    @Volatile private var helper: HelperPipe? = null
    @Volatile private var owner: Link? = null
    private var server: ServerSocket? = null
    val ready get() = helper != null

    /** The key sits where only Tandem and adb can read it. Its name lets the Mac tell which phone it has on the cable. */
    private fun key(): ByteArray {
        val dir = Hub.app.getExternalFilesDir(null)!!; val f = File(dir, "helper-${Hub.store.id}.key")
        if (f.length() != 32L) { dir.listFiles()?.filter { it.name.startsWith("helper-") }?.forEach { it.delete() }; f.writeBytes(Crypto.random(32)) }
        return f.readBytes()
    }

    @Synchronized fun open() {
        if (server != null || android.os.Build.VERSION.SDK_INT < 33) return
        val s = runCatching { key(); ServerSocket(HELPER_PORT, 4, InetAddress.getLoopbackAddress()) }.getOrElse { Log.w("Tandem", "call helper port", it); return }
        server = s
        thread(name = "call-helper") { while (!s.isClosed) { val c = runCatching { s.accept() }.getOrNull() ?: continue; runCatching { greet(c) }.onFailure { c.close() } } }
    }
    @Synchronized fun shut() { stop(); server?.close(); server = null; helper?.close(); helper = null }

    /** Other apps can reach this port too, so both sides prove they hold the key. */
    private fun greet(c: Socket) {
        c.soTimeout = 3000; c.tcpNoDelay = true
        val key = key(); val p = HelperPipe(c); val theirs = p.read(32); val mine = Crypto.random(32)
        p.raw(mine + Crypto.hmac(key, "app".toByteArray() + theirs + mine))
        require(java.security.MessageDigest.isEqual(p.read(32), Crypto.hmac(key, "helper".toByteArray() + mine + theirs)))
        c.soTimeout = 0
        helper?.let { old -> runCatching { old.send('Q') } }
        helper = p; Log.i("Tandem", "call helper connected"); Hub.broadcast(Hub.status())
        thread(name = "call-sound") {
            urgent()
            runCatching { while (true) { val (t, d) = p.next(); if (helper !== p) break; if (t == 'A') owner?.call(d) else if (t == 'E') owner?.send(JSONObject(String(d))) } }
            p.close()
            if (helper === p) { helper = null; owner?.send(json("voice", "state" to "failed", "why" to "The call helper stopped.")); hurry(owner, false); owner = null; Hub.broadcast(Hub.status()) }
        }
    }

    // Wi-Fi power saving holds sound back by up to a tenth of a second, so it is off during a call.
    private val awake by lazy {
        val w = Hub.app.getSystemService(android.net.wifi.WifiManager::class.java)
        @Suppress("DEPRECATION") listOf(android.net.wifi.WifiManager.WIFI_MODE_FULL_HIGH_PERF, android.net.wifi.WifiManager.WIFI_MODE_FULL_LOW_LATENCY)
            .map { w.createWifiLock(it, "tandem:call").apply { setReferenceCounted(false) } }
    }
    private fun hurry(l: Link?, on: Boolean) { awake.forEach { runCatching { if (on) it.acquire() else it.release() } }; l?.hurry(on) }

    fun start(l: Link, m: JSONObject) {
        val h = helper ?: return l.send(json("voice", "state" to "failed", "why" to "The call helper isn't running."))
        owner = l; hurry(l, true); runCatching { h.send('S', m.toString().toByteArray()) }
    }
    fun muteRoom(l: Link, on: Boolean) { if (owner === l) runCatching { helper?.send('M', byteArrayOf(if (on) 1 else 0)) } }
    fun fromMac(l: Link, d: ByteArray) { if (owner === l) runCatching { helper?.send('A', d) } }
    fun stop(l: Link? = null) { if (owner == null || (l != null && owner !== l)) return; hurry(owner, false); owner = null; runCatching { helper?.send('X') } }
}
