package com.tayseer.tandem

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.KeyguardManager
import android.app.PendingIntent
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.content.BroadcastReceiver
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.media.projection.MediaProjectionConfig
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.service.quicksettings.TileService
import android.widget.Toast

/** Asks for unlock if needed, then shows Android's own "start sharing" prompt. */
class ConsentActivity : Activity() {
    companion object { @Volatile var live: ConsentActivity? = null }
    private var asked = false

    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        asked = b?.getBoolean("asked") ?: false
        setShowWhenLocked(true); setTurnScreenOn(true)
        if (asked) return
        unlockThenAsk()
    }

    /** Opens the keypad if the phone is locked. Also called when a PIN arrives, since this screen covers the lock screen. */
    fun unlockThenAsk() {
        val kg = getSystemService(KeyguardManager::class.java)
        if (!kg.isKeyguardLocked) { if (!asked) ask(); return }
        kg.requestDismissKeyguard(this, object : KeyguardManager.KeyguardDismissCallback() {
            override fun onDismissSucceeded() { if (!asked) ask() }
            // Nobody unlocked it this time. Stay, so the PIN can still come from the Mac; LinkService gives up after a while.
            override fun onDismissCancelled() {}
            override fun onDismissError() {}
        })
    }

    override fun onStart() { super.onStart(); live = this }
    override fun onDestroy() { if (live === this) live = null; super.onDestroy() }

    /** The Mac asked again while an earlier question was left behind, for example with the Home button. */
    override fun onNewIntent(i: Intent) { super.onNewIntent(i); if (asked) { finishActivity(round); asked = false }; unlockThenAsk() }

    override fun onSaveInstanceState(o: Bundle) { super.onSaveInstanceState(o); o.putBoolean("asked", asked) }

    private var round = 1
    private fun ask() {
        asked = true; round++
        val m = getSystemService(MediaProjectionManager::class.java)
        @Suppress("DEPRECATION")
        startActivityForResult(if (Build.VERSION.SDK_INT >= 34) m.createScreenCaptureIntent(MediaProjectionConfig.createConfigForDefaultDisplay())
            else m.createScreenCaptureIntent(), round)
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(r: Int, code: Int, data: Intent?) { if (r == round) done(code, data) }

    private fun done(code: Int, data: Intent?) { LinkService.live?.consent(code, data); finish() }
}

/** Pairs with the Mac over Bluetooth for call audio. The address came from that Mac over the encrypted link. */
@SuppressLint("MissingPermission")
class BluetoothActivity : Activity() {
    private val main = Handler(Looper.getMainLooper())
    private var device: BluetoothDevice? = null
    private var listening = false
    private val bond = object : BroadcastReceiver() {
        @Suppress("DEPRECATION")
        override fun onReceive(c: Context, i: Intent) {
            if (i.getParcelableExtra<BluetoothDevice>(BluetoothDevice.EXTRA_DEVICE)?.address != device?.address) return
            when (i.getIntExtra(BluetoothDevice.EXTRA_BOND_STATE, 0)) {
                BluetoothDevice.BOND_BONDED -> done(true)
                BluetoothDevice.BOND_NONE -> done(false)
            }
        }
    }

    override fun onCreate(b: Bundle?) { super.onCreate(b); begin() }
    override fun onNewIntent(i: Intent) { super.onNewIntent(i); setIntent(i); main.removeCallbacksAndMessages(null); begin() }

    private fun begin() {
        if (Build.VERSION.SDK_INT >= 31 && checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) != PackageManager.PERMISSION_GRANTED)
            requestPermissions(arrayOf(Manifest.permission.BLUETOOTH_CONNECT), 1)
        else pair()
    }

    override fun onRequestPermissionsResult(r: Int, p: Array<out String>, g: IntArray) {
        if (g.isEmpty()) return         // the question was replaced by a newer one
        if (g[0] == PackageManager.PERMISSION_GRANTED) pair() else done(false, "denied")
    }

    private fun pair() {
        val adapter = getSystemService(BluetoothManager::class.java)?.adapter
        if (adapter?.isEnabled != true) return done(false, "off")
        val address = intent.getStringExtra("mac").orEmpty().uppercase().replace('-', ':')
        if (!BluetoothAdapter.checkBluetoothAddress(address)) return done(false, "failed")
        val d = adapter.getRemoteDevice(address).also { device = it }
        if (d.bondState == BluetoothDevice.BOND_BONDED) return done(true)
        if (!listening) {
            listening = true
            val f = IntentFilter(BluetoothDevice.ACTION_BOND_STATE_CHANGED)
            if (Build.VERSION.SDK_INT >= 33) registerReceiver(bond, f, RECEIVER_EXPORTED) else registerReceiver(bond, f)
        }
        if (d.bondState == BluetoothDevice.BOND_NONE && !d.createBond()) return done(false, "failed")
        main.postDelayed({ done(false) }, 60_000)
    }

    private fun done(ok: Boolean, why: String = "") {
        main.removeCallbacksAndMessages(null)
        val name = if (ok) runCatching { getSystemService(BluetoothManager::class.java).adapter.name }.getOrNull().orEmpty() else ""
        Hub.links.firstOrNull { it.macId == intent.getStringExtra("link") }?.send(json("btBonded", "ok" to ok, "why" to why, "name" to name))
        finish()
    }

    override fun onDestroy() { main.removeCallbacksAndMessages(null); if (listening) unregisterReceiver(bond); super.onDestroy() }
}

private fun Activity.toMac(what: String) =
    Toast.makeText(this, if (Hub.links.isEmpty()) "Your Mac isn't connected" else "$what sent to ${Hub.links.first().macName}", Toast.LENGTH_SHORT).show()

class ShareActivity : Activity() {
    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        Hub.init(this)
        val l = Hub.links.firstOrNull()
        @Suppress("DEPRECATION")
        val uris: List<Uri> = if (intent.action == Intent.ACTION_SEND_MULTIPLE) intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM).orEmpty()
            else listOfNotNull(intent.getParcelableExtra(Intent.EXTRA_STREAM))
        val text = intent.getStringExtra(Intent.EXTRA_TEXT)
        var what = "Nothing"
        if (l != null) {
            var n = 0
            // Another app could point us at our own private files; only accept content it was allowed to share.
            uris.filter { it.scheme == "content" && it.authority?.contains(packageName) != true }.forEach { u ->
                runCatching { contentResolver.openFileDescriptor(u, "r") }.getOrNull()?.let { l.let { k -> Hub.files.send(k, name(u), it) }; n++ }
            }
            if (n > 0) what = if (n == 1) "File" else "$n files"
            else if (text != null) { l.send(json("clip", "text" to text, "shared" to true)); what = "Text" }
        }
        toMac(what); finish()
    }

    private fun name(u: Uri) = runCatching {
        contentResolver.query(u, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { if (it.moveToFirst()) it.getString(0) else null }
    }.getOrNull() ?: u.lastPathSegment ?: "file"
}

/** Android only lets the app in front read the clipboard, so the tile opens this for a moment. */
class ClipActivity : Activity() {
    private var done = false
    override fun onWindowFocusChanged(has: Boolean) {
        if (!has || done) return
        done = true
        Hub.init(this)
        val t = getSystemService(ClipboardManager::class.java).primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(this)?.toString()
        if (!t.isNullOrEmpty()) Hub.links.firstOrNull()?.send(json("clip", "text" to t))
        toMac(if (t.isNullOrEmpty()) "Nothing" else "Clipboard"); finish()
    }
}

class ClipTile : TileService() {
    override fun onClick() {
        val i = Intent(this, ClipActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        if (Build.VERSION.SDK_INT >= 34) startActivityAndCollapse(PendingIntent.getActivity(this, 0, i, PendingIntent.FLAG_IMMUTABLE))
        else @Suppress("DEPRECATION", "StartActivityAndCollapseDeprecated") startActivityAndCollapse(i)
    }
}
