package com.tayseer.tandem

import android.app.Application
import android.content.AttributionSource
import android.content.Context
import android.content.ContextWrapper
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.os.Environment
import android.os.Looper
import android.os.Process
import org.json.JSONObject
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.net.InetAddress
import java.net.Socket
import java.util.concurrent.ArrayBlockingQueue
import kotlin.concurrent.thread

const val VOICE_RATE = 16_000
const val HELPER_PORT = 47801

/** One byte of type, four of length, then the data. Only ever used inside the phone. */
class HelperPipe(private val s: Socket) {
    val input = DataInputStream(s.getInputStream().buffered(1 shl 14))
    private val output = DataOutputStream(s.getOutputStream().buffered(1 shl 14))
    fun send(type: Char, d: ByteArray = ByteArray(0)) = synchronized(output) { output.writeByte(type.code); output.writeInt(d.size); output.write(d); output.flush() }
    fun raw(d: ByteArray) = synchronized(output) { output.write(d); output.flush() }
    fun read(n: Int) = ByteArray(n).also { input.readFully(it) }
    fun next(): Pair<Char, ByteArray> { val t = input.readByte().toInt().toChar(); val n = input.readInt(); require(n in 0..65_536); return t to read(n) }
    fun close() { runCatching { s.close() } }
}

/**
 * Carries the sound of phone calls. Android only lets the system and adb's shell user do this, so Tandem on the Mac
 * starts this once over USB with app_process, and it then runs on its own until the phone restarts.
 * It does nothing but call sound, and only for the Tandem app, which proves itself with a key other apps can't read.
 */
object CallHelper {
    private lateinit var audio: AudioManager
    @Volatile private var run: Run? = null

    @JvmStatic fun main(args: Array<String>) {
        @Suppress("DEPRECATION") Looper.prepareMainLooper()
        // Made directly: the one from getSystemService would lack the shell package's name.
        if (android.os.Build.VERSION.SDK_INT < 33) { println("needs Android 13"); System.exit(1) }
        audio = AudioManager::class.java.getConstructor(Context::class.java).newInstance(shellContext())
        if (args.firstOrNull() == "check") { check(); System.exit(0) }
        thread { while (true) { runCatching { serve() }; run?.stop(); Thread.sleep(3000) } }
        // Tandem was updated or removed: leave, so the Mac starts the new version. Never in the middle of a call.
        val apk = File(System.getenv("CLASSPATH") ?: "")
        thread { while (true) { Thread.sleep(3000); if (!apk.exists() && run == null) System.exit(0) } }
        Looper.loop()
    }

    /** Sound APIs check that the caller's package matches its user, so act as the shell package. */
    private fun shellContext(): Context {
        val at = Class.forName("android.app.ActivityThread")
        val t = at.getMethod("systemMain").invoke(null)
        val base = (at.getMethod("getSystemContext").invoke(t) as Context).createPackageContext("com.android.shell", 0)
        val shell = object : ContextWrapper(base) {
            override fun getPackageName() = "com.android.shell"
            override fun getOpPackageName() = "com.android.shell"
            override fun getAttributionSource() = AttributionSource.Builder(Process.myUid()).setPackageName("com.android.shell").build()
            override fun getApplicationContext(): Context = this
        }
        val app = Application()
        ContextWrapper::class.java.getDeclaredField("mBase").apply { isAccessible = true }.set(app, shell)
        at.getDeclaredField("mInitialApplication").apply { isAccessible = true }.set(t, app)
        return shell
    }

    private fun serve() {
        val dir = File(Environment.getExternalStorageDirectory(), "Android/data/com.tayseer.tandem/files")
        val key = (dir.listFiles() ?: return).first { it.name.startsWith("helper-") }.readBytes()
        Socket(InetAddress.getLoopbackAddress(), HELPER_PORT).use { s ->
            s.tcpNoDelay = true; s.soTimeout = 5000
            val p = HelperPipe(s); val mine = Crypto.random(32)
            p.raw(mine)
            val theirs = p.read(32)
            require(java.security.MessageDigest.isEqual(p.read(32), Crypto.hmac(key, "app".toByteArray() + mine + theirs)))
            p.raw(Crypto.hmac(key, "helper".toByteArray() + theirs + mine))
            s.soTimeout = 0; urgent()
            while (true) {
                val (t, d) = p.next()
                when (t) {
                    'S' -> { run?.stop(); val o = JSONObject(String(d)); run = Run(p, o.optBoolean("mute", true), o.optBoolean("test")).also { it.start() } }
                    'M' -> run?.mute(d.firstOrNull()?.toInt() == 1)
                    'X' -> { run?.stop(); run = null }
                    'A' -> run?.play(d)
                    'Q' -> { run?.stop(); System.exit(0) }        // a newer helper took over
                }
            }
        }
    }

    private fun format(mask: Int) = AudioFormat.Builder().setSampleRate(VOICE_RATE).setEncoding(AudioFormat.ENCODING_PCM_16BIT).setChannelMask(mask).build()
    private fun <T> hidden(name: String, mask: Int): T = try {
        @Suppress("UNCHECKED_CAST")
        AudioManager::class.java.getMethod(name, AudioFormat::class.java).invoke(audio, format(mask)) as T
    } catch (e: java.lang.reflect.InvocationTargetException) { throw e.targetException }
    private fun hear() = hidden<AudioRecord>("getCallDownlinkExtractionAudioRecord", AudioFormat.CHANNEL_IN_MONO)
    private fun speak() = hidden<AudioTrack>("getCallUplinkInjectionAudioTrack", AudioFormat.CHANNEL_OUT_MONO)

    /** One call. Everything it changes on the phone is put back when it stops. */
    private class Run(val pipe: HelperPipe, private var muted: Boolean, private val test: Boolean) {
        @Volatile private var on = true
        private val queue = ArrayBlockingQueue<ByteArray>(15)     // 150 ms; the oldest goes first when the network catches up
        private var worker: Thread? = null

        fun start() { worker = thread { work() } }
        fun play(d: ByteArray) { while (!queue.offer(d)) queue.poll() }
        fun mute(m: Boolean) { muted = m; if (on) runCatching { audio.isMicrophoneMute = m } }
        fun stop() { on = false; worker?.join(2000) }
        private fun tell(state: String, why: String = "") = runCatching { pipe.send('E', json("voice", "state" to state, "why" to why).toString().toByteArray()) }

        private fun work() {
            var rec: AudioRecord? = null; var track: AudioTrack? = null; var speaker: Thread? = null
            val wasMuted = audio.isMicrophoneMute; val volume = audio.getStreamVolume(AudioManager.STREAM_VOICE_CALL)
            try {
                if (test) { check(audio.mode == AudioManager.MODE_NORMAL) { "the phone is busy" }; audio.mode = AudioManager.MODE_IN_CALL }
                val until = System.currentTimeMillis() + 20_000
                while (on && audio.mode != AudioManager.MODE_IN_CALL) { check(System.currentTimeMillis() < until) { "no call" }; Thread.sleep(50) }
                if (!on) return
                rec = hear(); check(rec.state == AudioRecord.STATE_INITIALIZED) { "can't hear the call" }
                track = speak(); check(track.state == AudioTrack.STATE_INITIALIZED) { "can't speak into the call" }
                track.bufferSizeInFrames = VOICE_RATE / 25          // 40 ms; Android rounds it up to what the phone can do
                rec.startRecording(); track.play()
                runCatching { audio.isMicrophoneMute = muted }
                runCatching { audio.setStreamVolume(AudioManager.STREAM_VOICE_CALL, audio.getStreamMinVolume(AudioManager.STREAM_VOICE_CALL), 0) }
                val out = track
                speaker = thread {
                    urgent(); var low = Int.MAX_VALUE; var n = 0; var dropped = 0; var sum = 0L; var all = 0; var gaps = out.underrunCount
                    while (on) {
                        val d = queue.poll(100, java.util.concurrent.TimeUnit.MILLISECONDS) ?: continue
                        if (out.write(d, 0, d.size) < 0) break
                        low = minOf(low, queue.size); sum += queue.size; all++
                        if (++n < 100) continue
                        // Whatever was never needed in the last second is only delay.
                        repeat(low - 1) { if (queue.poll() != null) dropped++ }
                        val g = out.underrunCount
                        if (g - gaps > 2 && out.bufferSizeInFrames < VOICE_RATE / 10) out.bufferSizeInFrames += VOICE_RATE / 100
                        gaps = g; n = 0; low = Int.MAX_VALUE
                    }
                    android.util.Log.i("TandemCall", "to the call: $all packets, waiting ${if (all > 0) sum * 10 / all else 0} ms, track ${out.bufferSizeInFrames * 1000 / VOICE_RATE} ms, dropped $dropped, gaps $gaps")
                }
                tell("talking"); urgent()
                val b = ByteArray(VOICE_RATE / 100 * 2)
                while (on) { val n = rec.read(b, 0, b.size); check(n >= 0) { "the call's sound stopped ($n)" }; if (n > 0) pipe.send('A', b.copyOf(n)) }
            } catch (e: Throwable) { if (on) tell("failed", e.message ?: e.toString()) } finally {
                on = false; speaker?.join(1000)
                runCatching { rec?.stop() }; rec?.release(); runCatching { track?.stop() }; track?.release()
                if (test) runCatching { audio.mode = AudioManager.MODE_NORMAL }
                runCatching { audio.isMicrophoneMute = wasMuted }
                runCatching { audio.setStreamVolume(AudioManager.STREAM_VOICE_CALL, volume, 0) }
            }
        }
    }

    /** `app_process / com.tayseer.tandem.CallHelper check`: does this phone allow it at all? No call needed. */
    private fun check() {
        println("allowed: " + runCatching { AudioManager::class.java.getMethod("isPstnCallAudioInterceptable").invoke(audio) }.getOrElse { it.toString() })
        val before = audio.mode
        if (before != AudioManager.MODE_NORMAL) return println("busy, mode $before")
        try {
            audio.mode = AudioManager.MODE_IN_CALL; Thread.sleep(300)
            println("mode: ${audio.mode}")
            runCatching { hear().run { val b = ByteArray(640); val s = state; startRecording(); val n = (1..10).map { read(b, 0, 640, AudioRecord.READ_NON_BLOCKING).also { Thread.sleep(30) } }; stop(); release(); "state $s, read $n" } }.let { println("hear: ${it.getOrElse { e -> e.toString() }}") }
            runCatching { speak().run { val s = state; play(); val n = (1..10).map { write(ByteArray(640), 0, 640, AudioTrack.WRITE_NON_BLOCKING).also { Thread.sleep(20) } }; val h = playbackHeadPosition; stop(); release(); "state $s, wrote $n, played $h" } }.let { println("speak: ${it.getOrElse { e -> e.toString() }}") }
        } finally { audio.mode = before }
    }
}
