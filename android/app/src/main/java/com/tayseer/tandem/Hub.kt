package com.tayseer.tandem

import android.Manifest
import android.annotation.SuppressLint
import android.content.*
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.MediaPlayer
import android.media.RingtoneManager
import android.os.BatteryManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.update
import org.json.JSONObject
import java.util.concurrent.CopyOnWriteArrayList

class PairPrompt(val name: String, val code: String, val answer: (Boolean) -> Unit)

data class Ui(
    val macs: List<PairedMac> = emptyList(),
    val online: Set<String> = emptySet(),
    val pairingUntil: Long = 0,
    val prompt: PairPrompt? = null,
    val mirroring: Boolean = false,
    val port: Int = 0,
)

/** Where the service, the connections and the screens meet. */
@SuppressLint("StaticFieldLeak")   // application context only
object Hub {
    lateinit var app: Context; private set
    lateinit var store: Store; private set
    lateinit var files: Files; private set
    lateinit var calls: Calls; private set
    lateinit var texts: Texts; private set
    val ui = MutableStateFlow(Ui())
    val links = CopyOnWriteArrayList<Link>()
    val main = Handler(Looper.getMainLooper())
    @Volatile var isForeground = false
    private var ready = false

    @Synchronized fun init(ctx: Context) {
        if (ready) return
        ready = true
        app = ctx.applicationContext; store = Store(app); files = Files(app); calls = Calls(app); texts = Texts(app)
        ui.update { it.copy(macs = store.macs()) }
    }

    // ---- pairing

    fun openPairing(on: Boolean) = ui.update { it.copy(pairingUntil = if (on) System.currentTimeMillis() + 180_000 else 0) }

    /** Only one pairing, and only while the user has the pairing screen open. */
    @Synchronized fun takePairingSlot(): Boolean {
        if (ui.value.pairingUntil < System.currentTimeMillis()) return false
        openPairing(false)
        return true
    }

    fun showPairing(p: PairPrompt?) = ui.update { it.copy(prompt = p) }

    fun forget(id: String) {
        store.forget(id)
        links.filter { it.macId == id }.forEach { it.close() }
        ui.update { it.copy(macs = store.macs()) }
    }

    // ---- connections

    private fun refresh() = ui.update { it.copy(macs = store.macs(), online = links.map { l -> l.macId }.toSet()) }

    fun onOpen(l: Link) {
        links.filter { it.macId == l.macId }.forEach { it.close() }   // the Mac reconnected
        links.add(l); refresh()
        l.send(status())
        LinkService.live?.mirror?.takeIf { it.link.macId == l.macId }?.let { l.send(json("mirror", "state" to "paused")) }
        calls.current?.let { l.send(it) }
        NotifyService.live?.sendAll(l)
        LinkService.live?.updateNotification()
    }

    fun onClose(l: Link) {
        links.remove(l); refresh()
        files.drop(l)
        LinkService.live?.run { mirror?.takeIf { it.link === l }?.let { m -> main.post { m.pause(); ControlService.live?.release() } }; updateNotification() }
    }

    fun broadcast(o: JSONObject) = links.forEach { it.send(o) }

    private fun wifiIp(): String {
        val cm = app.getSystemService(android.net.ConnectivityManager::class.java)
        @Suppress("DEPRECATION")
        val wifi = cm.allNetworks.firstOrNull { cm.getNetworkCapabilities(it)?.run { hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI) && !hasTransport(android.net.NetworkCapabilities.TRANSPORT_VPN) } == true }
        return wifi?.let { cm.getLinkProperties(it) }?.linkAddresses?.firstOrNull { it.address is java.net.Inet4Address }?.address?.hostAddress ?: ""
    }

    val locked get() = app.getSystemService(android.app.KeyguardManager::class.java).isKeyguardLocked

    fun has(p: String) = app.checkSelfPermission(p) == PackageManager.PERMISSION_GRANTED

    fun status(): JSONObject {
        val b = app.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val level = b?.let { it.getIntExtra(BatteryManager.EXTRA_LEVEL, 0) * 100 / it.getIntExtra(BatteryManager.EXTRA_SCALE, 100).coerceAtLeast(1) } ?: -1
        return json("status", "name" to store.deviceName, "model" to Link.model, "battery" to level,
            "charging" to ((b?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: 0) != 0),
            "canControl" to (ControlService.live != null), "canNotify" to (NotifyService.live != null),
            "canCall" to (has(Manifest.permission.ANSWER_PHONE_CALLS) && has(Manifest.permission.READ_PHONE_STATE)),
            "canText" to texts.allowed, "canAudio" to has(Manifest.permission.RECORD_AUDIO), "mirroring" to (LinkService.live?.mirror != null)).put("locked", locked).put("sim", app.getSystemService(android.telephony.TelephonyManager::class.java).run { simCountryIso.orEmpty().ifEmpty { networkCountryIso.orEmpty() } }.uppercase()).put("ip", wifiIp()).put("port", ui.value.port)
    }

    fun onMessage(l: Link, m: JSONObject) {
        when (val t = m.getString("t")) {
            "status" -> l.send(status())
            "mirrorStart" -> main.post { LinkService.live?.requestMirror(l, m) }
            "mirrorPause" -> main.post { LinkService.live?.mirror?.takeIf { it.link === l }?.pause(); ControlService.live?.release() }
            "unlock" -> if (LinkService.live?.isFor(l) == true) main.post {
                val c = ControlService.live
                if (c == null) l.send(json("unlock", "ok" to false, "why" to "off")) else c.unlock(m.getString("pin")) { ok, why -> l.send(json("unlock", "ok" to ok, "why" to why)) }
            }
            "mirrorStop" -> main.post { LinkService.live?.stopMirror("stopped") }
            "keyframe" -> LinkService.live?.mirror?.requestKeyframe()
            "touch", "text", "key" -> {
                // Remote input is only honoured for the Mac that is watching the screen.
                if (LinkService.live?.mirror?.run { link === l && !paused } == true) main.post { ControlService.live?.handle(t, m) }
            }
            "answer" -> calls.answer()
            "hangup" -> calls.hangup()
            "dial" -> calls.dial(m.getString("number"), l)
            "callLog" -> l.send(calls.log())
            "texts" -> l.send(texts.list())
            "thread" -> l.send(texts.thread(m.getLong("id")))
            "sendText" -> texts.send(m.getString("number"), m.getString("text"), m.getString("key"), m.optLong("id"), l)
            "allContacts" -> l.send(calls.contacts())
            "contacts" -> l.send(calls.search(m.getString("q")))
            "notifReply" -> NotifyService.live?.reply(m.getString("key"), m.getString("text"))
            "notifDismiss" -> NotifyService.live?.dismiss(m.getString("key"))
            "clip" -> main.post { setClip(m.getString("text")) }
            "btCheck" -> main.post {       // the phone's list can lag a moment behind the Mac's
                val want = m.getString("mac").filter { it.isLetterOrDigit() }.uppercase()
                fun look(n: Int) {
                    @SuppressLint("MissingPermission")
                    val ok = runCatching { app.getSystemService(android.bluetooth.BluetoothManager::class.java).adapter.bondedDevices.any { it.address.replace(":", "").uppercase() == want } }.getOrDefault(false)
                    if (ok || n == 0) l.send(json("btBonded", "ok" to ok)) else main.postDelayed({ look(n - 1) }, 500)
                }
                look(10)
            }
            "btSetup" -> main.post { runCatching {
                (ControlService.live ?: LinkService.live ?: app).startActivity(Intent(app, FindableActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK).putExtra("mac", l.macName))
            } }
            "ring" -> main.post { ring(m.optBoolean("on", true)) }
            "file" -> files.begin(l, m)
            "fileEnd" -> files.end(l, m)
            "unpair" -> forget(l.macId)
        }
    }

    fun setClip(text: String) = app.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("From Mac", text))

    // ---- find my phone

    private var ringer: MediaPlayer? = null
    private val stopRing = Runnable { ring(false) }
    private fun ring(on: Boolean) {
        main.removeCallbacks(stopRing)
        ringer?.run { stop(); release() }; ringer = null
        if (!on) return
        val uri = RingtoneManager.getActualDefaultRingtoneUri(app, RingtoneManager.TYPE_RINGTONE) ?: Settings.System.DEFAULT_RINGTONE_URI
        ringer = runCatching { MediaPlayer().apply {
            // Alarm stream, so it is heard even when the ringer is silent.
            setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ALARM).build())
            setDataSource(app, uri); isLooping = true; prepare(); start()
        } }.getOrNull()
        main.postDelayed(stopRing, 20_000)
    }

    val isXiaomi get() = Build.MANUFACTURER.lowercase() in listOf("xiaomi", "redmi", "poco")
}
