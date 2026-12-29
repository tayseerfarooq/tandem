package com.tayseer.tandem

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.*
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.*
import android.util.DisplayMetrics
import android.util.Log
import android.view.Display
import android.view.Surface
import org.json.JSONObject
import java.nio.ByteBuffer
import kotlin.concurrent.thread
import kotlin.math.max

/** Screen (H.264) and playing sound (PCM) for one Mac. */
class Mirror(private val ctx: Context, @Volatile var link: Link, code: Int, data: Intent, opts: JSONObject) {
    private val maxSide = opts.optInt("maxSide", 1920).coerceIn(640, 3200)
    private val bitrate = opts.optInt("bitrate", 12_000_000).coerceIn(1_000_000, 40_000_000)
    private val wantAudio = opts.optBoolean("audio", true) && Hub.has(android.Manifest.permission.RECORD_AUDIO)
    private val projection: MediaProjection = ctx.getSystemService(MediaProjectionManager::class.java).getMediaProjection(code, data)!!
    private val dm = ctx.getSystemService(DisplayManager::class.java)
    private val worker = HandlerThread("mirror").apply { start() }
    private val h = Handler(worker.looper)
    private var codec: MediaCodec? = null
    private var surface: Surface? = null
    private var display: VirtualDisplay? = null
    private var size = 0 to 0
    private var dropping = false
    @Volatile private var running = true
    private var recorder: AudioRecord? = null
    @Volatile var paused = false; private set

    // Lets the screen dim but not switch off: Android ends mirroring when the phone locks.
    @Suppress("DEPRECATION")
    private val awake = ctx.getSystemService(PowerManager::class.java)
        .newWakeLock(PowerManager.SCREEN_DIM_WAKE_LOCK or PowerManager.ACQUIRE_CAUSES_WAKEUP, "tandem:mirror").apply { setReferenceCounted(false) }

    private val rotation = object : DisplayManager.DisplayListener {
        override fun onDisplayAdded(id: Int) {}
        override fun onDisplayRemoved(id: Int) {}
        override fun onDisplayChanged(id: Int) { if (id == Display.DEFAULT_DISPLAY && running && !paused && realSize() != size) configure() }
    }

    private fun realSize(): Pair<Int, Int> = DisplayMetrics().let {
        @Suppress("DEPRECATION") dm.getDisplay(Display.DEFAULT_DISPLAY).getRealMetrics(it); it.widthPixels to it.heightPixels
    }

    @SuppressLint("WakelockTimeout")
    fun start() {
        awake.acquire()
        projection.registerCallback(object : MediaProjection.Callback() {
            override fun onStop() { Hub.main.post { if (LinkService.live?.mirror === this@Mirror) LinkService.live?.stopMirror("ended") } }
        }, h)
        h.post { try { configure() } catch (e: Exception) {
            Log.e("Tandem", "encoder", e); Hub.main.post { LinkService.live?.stopMirror("failed") }
        } }
        dm.registerDisplayListener(rotation, h)
        if (wantAudio) startAudio()
    }

    /** Builds an encoder for the current orientation and points the one virtual display at it. */
    private fun configure() {
        val (w, ht) = realSize(); size = w to ht
        val k = minOf(1f, maxSide.toFloat() / max(w, ht))
        val ew = (w * k).toInt() / 8 * 8; val eh = (ht * k).toInt() / 8 * 8
        val old = codec; val oldSurface = surface
        val c = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        c.setCallback(output, h)
        val f = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, ew, eh).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_BIT_RATE, bitrate); setInteger(MediaFormat.KEY_FRAME_RATE, 60)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 10); setInteger(MediaFormat.KEY_PRIORITY, 0)
            setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0); setInteger(MediaFormat.KEY_LATENCY, 1)
            setLong(MediaFormat.KEY_REPEAT_PREVIOUS_FRAME_AFTER, 100_000)   // keep a still screen sharp
        }
        c.configure(f, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        val s = c.createInputSurface(); c.start()
        codec = c; surface = s; dropping = false
        link.send(json("video", "w" to ew, "h" to eh))
        val dpi = ctx.resources.displayMetrics.densityDpi
        val d = display
        if (d == null) display = projection.createVirtualDisplay("Tandem", ew, eh, dpi, DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, s, null, h)
        else { d.surface = null; d.resize(ew, eh, dpi); d.surface = s }
        old?.run { runCatching { stop() }; release() }; oldSurface?.release()
    }

    private val output = object : MediaCodec.Callback() {
        override fun onInputBufferAvailable(c: MediaCodec, i: Int) {}
        override fun onOutputFormatChanged(c: MediaCodec, f: MediaFormat) {}
        override fun onError(c: MediaCodec, e: MediaCodec.CodecException) {
            Log.e("Tandem", "encoder error", e)
            if (c === codec) Hub.main.post { LinkService.live?.stopMirror("failed") }
        }
        override fun onOutputBufferAvailable(c: MediaCodec, i: Int, info: MediaCodec.BufferInfo) {
            if (c !== codec || !running) return
            if (paused) { c.releaseOutputBuffer(i, false); return }
            val config = info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0
            val key = info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME != 0
            // If Wi-Fi falls behind, skip ahead to a fresh picture instead of showing an old one late.
            if (!config && !dropping && link.videoBacklog > 1_000_000) { dropping = true }
            if (dropping && link.videoBacklog < 200_000) { if (key) dropping = false else requestKeyframe() }
            if (info.size > 0 && (config || !dropping)) {
                val b = c.getOutputBuffer(i)!!.apply { position(info.offset); limit(info.offset + info.size) }
                link.video(ByteArray(info.size).also { b.get(it) })
            }
            c.releaseOutputBuffer(i, false)
        }
    }

    fun requestKeyframe() { h.post { runCatching { codec?.setParameters(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0) }) } } }

    // ---- sound

    @SuppressLint("MissingPermission")
    private fun startAudio() {
        val fmt = AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT).setSampleRate(48_000).setChannelMask(AudioFormat.CHANNEL_IN_STEREO).build()
        val cfg = AudioPlaybackCaptureConfiguration.Builder(projection)
            .addMatchingUsage(AudioAttributes.USAGE_MEDIA).addMatchingUsage(AudioAttributes.USAGE_GAME).addMatchingUsage(AudioAttributes.USAGE_UNKNOWN).build()
        val r = runCatching { AudioRecord.Builder().setAudioFormat(fmt).setBufferSizeInBytes(48_000 * 4 / 5).setAudioPlaybackCaptureConfig(cfg).build() }
            .getOrNull()?.takeIf { it.state == AudioRecord.STATE_INITIALIZED } ?: return
        recorder = r
        quiet(true)
        r.startRecording()
        thread(name = "audio") {
            val buf = ByteArray(480 * 4 * 2)           // 20 ms
            while (running) {
                val n = r.read(buf, 0, buf.size)
                if (n <= 0) break
                if (!paused && (0 until n).any { buf[it].toInt() != 0 }) link.audio(buf.copyOf(n))   // silence costs nothing
            }
            runCatching { r.stop() }; r.release()
        }
    }

    /** Capture is taken before the volume control, so the phone can be silent while the Mac plays. */
    private fun quiet(on: Boolean) {
        val am = ctx.getSystemService(AudioManager::class.java)
        if (!on) return restoreVolume(ctx)
        // Saved on disk, so the volume comes back even if the app is killed while mirroring.
        val v = am.getStreamVolume(AudioManager.STREAM_MUSIC)
        if (v > 0) Hub.store.prefs.edit().putInt("volume", v).commit()
        runCatching { am.setStreamVolume(AudioManager.STREAM_MUSIC, 0, 0) }
    }

    companion object {
        fun restoreVolume(ctx: Context) {
            val v = Hub.store.prefs.getInt("volume", 0)
            if (v == 0) return
            val am = ctx.getSystemService(AudioManager::class.java)
            // Leave it alone if the user changed the volume meanwhile.
            if (am.getStreamVolume(AudioManager.STREAM_MUSIC) == 0) runCatching { am.setStreamVolume(AudioManager.STREAM_MUSIC, v, 0) }
            Hub.store.prefs.edit().remove("volume").commit()
        }
    }

    /** The Mac closed its window. Nothing is sent, but Android's permission stays valid, so reopening doesn't ask again. */
    fun pause() {
        if (paused) return
        paused = true
        if (awake.isHeld) awake.release()
        if (recorder != null) quiet(false)
        h.post { display?.surface = null }
    }

    @SuppressLint("WakelockTimeout")
    fun resume(l: Link) {
        link = l
        awake.acquire()
        if (paused && recorder != null) quiet(true)
        paused = false
        h.post { runCatching { configure() }.onFailure { Log.e("Tandem", "resume", it); Hub.main.post { LinkService.live?.stopMirror("failed") } } }
    }

    fun stop() {
        running = false
        dm.unregisterDisplayListener(rotation)
        if (awake.isHeld) awake.release()
        if (recorder != null) quiet(false)
        h.post {
            display?.release(); codec?.run { runCatching { stop() }; release() }; surface?.release()
            runCatching { projection.stop() }
            worker.quitSafely()
        }
    }
}
