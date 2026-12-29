package com.tayseer.tandem

import android.app.*
import android.content.*
import android.content.pm.ServiceInfo
import android.net.*
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.IBinder
import android.os.PowerManager
import android.telephony.TelephonyManager
import android.util.Log
import kotlinx.coroutines.flow.update
import org.json.JSONObject
import java.net.ServerSocket
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread

/** Always-on foreground service: advertises over Bonjour and accepts the paired Macs. */
class LinkService : Service() {
    companion object {
        @Volatile var live: LinkService? = null
        const val PORT = 47800
        const val SERVICE = "_tandem._tcp"
        /** Android always brings the notification and control services back, but gives up on this one after a few kills. */
        fun wake(c: Context) { if (live == null && Hub.store.macs().isNotEmpty()) start(c) }

        fun start(c: Context) = runCatching { c.startForegroundService(Intent(c, LinkService::class.java)) }
            .onFailure { Log.w("Tandem", "could not start service", it) }
    }

    private var server: ServerSocket? = null
    private lateinit var nsd: NsdManager
    private var registration: NsdManager.RegistrationListener? = null
    @Volatile var mirror: Mirror? = null; private set
    private var wanted: Pair<Link, JSONObject>? = null
    private val handshakes = AtomicInteger()

    override fun onBind(i: Intent?): IBinder? = null
    override fun onStartCommand(i: Intent?, f: Int, id: Int): Int = START_STICKY

    override fun onCreate() {
        super.onCreate()
        Hub.init(this)
        getSystemService(NotificationManager::class.java).run {
            createNotificationChannel(NotificationChannel("link", "Connection", NotificationManager.IMPORTANCE_MIN))
            deleteNotificationChannel("ask")          // from older versions
        }
        goForeground(false)
        live = this
        for (wait in longArrayOf(1_500, 8_000)) Hub.main.postDelayed({ if (live === this) ControlService.restore(this) }, wait)
        Mirror.restoreVolume(this)
        nsd = getSystemService(NsdManager::class.java)
        thread(name = "server") { serve() }
        registerReceiver(Hub.calls.receiver, IntentFilter(TelephonyManager.ACTION_PHONE_STATE_CHANGED), RECEIVER_EXPORTED_COMPAT)
        registerReceiver(battery, IntentFilter().apply {
            addAction(Intent.ACTION_BATTERY_CHANGED); addAction(Intent.ACTION_POWER_CONNECTED); addAction(Intent.ACTION_POWER_DISCONNECTED)
        })
        watchContacts()
        registerReceiver(lock, IntentFilter().apply { addAction(Intent.ACTION_SCREEN_OFF); addAction(Intent.ACTION_SCREEN_ON); addAction(Intent.ACTION_USER_PRESENT) })
        getSystemService(ConnectivityManager::class.java).registerNetworkCallback(
            NetworkRequest.Builder().addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build(), network)
    }

    private val RECEIVER_EXPORTED_COMPAT get() = if (android.os.Build.VERSION.SDK_INT >= 33) RECEIVER_EXPORTED else 0

    override fun onDestroy() {
        live = null
        stopMirror("stopped")
        runCatching { unregisterReceiver(Hub.calls.receiver) }
        runCatching { unregisterReceiver(battery) }
        runCatching { unregisterReceiver(lock) }
        if (watching) contentResolver.unregisterContentObserver(contacts)
        if (watchingTexts) contentResolver.unregisterContentObserver(texts)
        runCatching { getSystemService(ConnectivityManager::class.java).unregisterNetworkCallback(network) }
        registration?.let { runCatching { nsd.unregisterService(it) } }
        runCatching { server?.close() }; Voice.shut()
        Hub.links.forEach { it.close() }
        super.onDestroy()
    }

    // ---- server + Bonjour

    private fun serve() {
        Voice.open()
        val s = runCatching { ServerSocket(PORT) }.getOrElse { ServerSocket(0) }
        server = s
        Hub.ui.update { it.copy(port = s.localPort) }
        Hub.main.post { advertise() }
        while (!s.isClosed) {
            val c = runCatching { s.accept() }.getOrNull() ?: continue
            if (handshakes.get() >= 8) { c.close(); continue }
            handshakes.incrementAndGet()
            thread(name = "link") { try { Link(c, Hub.store).run() } catch (e: Exception) { Log.w("Tandem", e) } finally { handshakes.decrementAndGet() } }
        }
    }

    fun advertise() {
        val port = server?.localPort ?: return
        registration?.let { runCatching { nsd.unregisterService(it) } }
        val info = NsdServiceInfo().apply {
            serviceName = Hub.store.deviceName; serviceType = SERVICE; setPort(port)
            setAttribute("id", Hub.store.id); setAttribute("model", Link.model.take(60)); setAttribute("v", "1")
        }
        registration = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(i: NsdServiceInfo) { Log.i("Tandem", "Bonjour: ${i.serviceName} $SERVICE port $port") }
            override fun onRegistrationFailed(i: NsdServiceInfo, e: Int) { Log.w("Tandem", "Bonjour failed: $e") }
            override fun onServiceUnregistered(i: NsdServiceInfo) {}
            override fun onUnregistrationFailed(i: NsdServiceInfo, e: Int) {}
        }.also { nsd.registerService(info, NsdManager.PROTOCOL_DNS_SD, it) }
    }

    private val network = object : ConnectivityManager.NetworkCallback() {
        private val again = Runnable { advertise() }
        override fun onAvailable(n: Network) { Hub.main.removeCallbacks(again); Hub.main.postDelayed(again, 1500) }
    }

    private val battery = object : BroadcastReceiver() {
        private var lastSent = ""
        override fun onReceive(c: Context, i: Intent) {
            if (Hub.links.isEmpty()) return
            val s = Hub.status()
            if (s.toString() != lastSent) { lastSent = s.toString(); Hub.broadcast(s) }
        }
    }

    private val lock = object : BroadcastReceiver() {
        private val tell = Runnable { Hub.broadcast(json("lock", "locked" to Hub.locked)) }
        override fun onReceive(c: Context, i: Intent) { tell.run(); Hub.main.removeCallbacks(tell); Hub.main.postDelayed(tell, 1200) }
    }

    /** Edits on the phone show up on the Mac a few seconds later. */
    private val contacts = object : android.database.ContentObserver(Hub.main) {
        private val send = Runnable { thread { if (Hub.links.isNotEmpty()) Hub.broadcast(Hub.calls.contacts()) } }
        override fun onChange(self: Boolean) { Hub.main.removeCallbacks(send); Hub.main.postDelayed(send, 3000) }
    }
    private var watching = false
    private val texts = object : android.database.ContentObserver(Hub.main) {
        private val send = Runnable { thread { if (Hub.links.isNotEmpty()) Hub.broadcast(Hub.texts.list()) } }
        override fun onChange(self: Boolean) { Hub.main.removeCallbacks(send); Hub.main.postDelayed(send, 600) }
    }
    private var watchingTexts = false
    /** Called again whenever permissions may have changed. */
    fun watchContacts() {
        if (!watchingTexts && Hub.texts.allowed) {
            watchingTexts = true
            contentResolver.registerContentObserver(android.provider.Telephony.Sms.CONTENT_URI, true, texts)
            texts.onChange(false)
        }
        if (watching || !Hub.has(android.Manifest.permission.READ_CONTACTS)) return
        watching = true
        contentResolver.registerContentObserver(android.provider.ContactsContract.Contacts.CONTENT_URI, true, contacts)
        contacts.onChange(false)
    }

    // ---- notification

    private fun notification(): Notification {
        val names = Hub.links.joinToString { it.macName }
        return Notification.Builder(this, "link").setSmallIcon(R.drawable.ic_stat).setOngoing(true)
            .setContentTitle(when { mirror?.paused == false -> "Showing this screen on ${mirror!!.link.macName}"; names.isNotEmpty() -> "Connected to $names"; else -> "Ready for your Mac" })
            .setContentIntent(PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE))
            .build()
    }

    private fun goForeground(projecting: Boolean) {
        var type = ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
        if (projecting) type = type or ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
        startForeground(1, notification(), type)
    }

    fun updateNotification() = getSystemService(NotificationManager::class.java).notify(1, notification())

    // ---- mirroring

    /** Unlocking is only accepted from the Mac that is showing, or has just asked to show, this screen. */
    fun isFor(l: Link) = wanted?.first === l || mirror?.run { link === l && !paused } == true

    fun requestMirror(l: Link, m: JSONObject) {
        mirror?.let {
            if (it.link.macId == l.macId) { it.resume(l); l.send(json("mirror", "state" to "on")); l.send(json("lock", "locked" to Hub.locked)); return }
            stopMirror("moved")
        }
        val ask0 = l to m
        wanted = ask0
        Hub.main.postDelayed({ if (wanted === ask0) { ConsentActivity.live?.finish(); consent(Activity.RESULT_CANCELED, null) } }, 120_000)
        l.send(json("mirror", "state" to "asking"))
        @Suppress("DEPRECATION")
        getSystemService(PowerManager::class.java).newWakeLock(
            PowerManager.SCREEN_BRIGHT_WAKE_LOCK or PowerManager.ACQUIRE_CAUSES_WAKEUP, "tandem:ask").acquire(8_000)
        ControlService.restore(this)
        openConsent(ask0, 16)
    }

    /**
     * Android only lets background apps open a screen in some cases; an enabled accessibility service is one.
     * After a restart or an update that service can take a few seconds to come back, so wait for it. Never asks on the phone.
     */
    private fun openConsent(ask: Pair<Link, JSONObject>, left: Int) {
        if (wanted !== ask) return
        val from = ControlService.live ?: if (Hub.isForeground) this else null
        if (from != null) from.startActivity(Intent(this, ConsentActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        else if (left > 0) Hub.main.postDelayed({ openConsent(ask, left - 1) }, 500)
        else { wanted = null; ask.first.send(json("mirror", "state" to "off", "why" to "blocked")) }
    }

    fun consent(code: Int, data: Intent?) {
        val (l, m) = wanted ?: return
        wanted = null
        if (code != Activity.RESULT_OK || data == null) { l.send(json("mirror", "state" to "off", "why" to "denied")); return }
        if (!l.open) return
        try {
            goForeground(true)                 // must happen before the projection is created
            mirror = Mirror(this, l, code, data, m).also { it.start() }
            Hub.ui.update { it.copy(mirroring = true) }
            updateNotification()
            l.send(json("mirror", "state" to "on"))
        } catch (e: Exception) {
            Log.e("Tandem", "mirror failed", e)
            l.send(json("error", "text" to "The phone could not start mirroring: ${e.message}"))
            stopMirror("failed")
        }
    }

    fun stopMirror(why: String) {
        val m = mirror
        mirror = null
        m?.stop()
        m?.link?.send(json("mirror", "state" to "off", "why" to why))
        ControlService.live?.release()
        Hub.ui.update { it.copy(mirroring = false) }
        if (live != null) goForeground(false)
    }
}

class BootReceiver : BroadcastReceiver() {
    override fun onReceive(c: Context, i: Intent) { Hub.init(c); if (Hub.store.macs().isNotEmpty()) LinkService.start(c) }
}
