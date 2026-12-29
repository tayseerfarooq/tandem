package com.tayseer.tandem

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.KeyguardManager
import android.app.PendingIntent
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.content.ClipboardManager
import android.content.Intent
import android.content.pm.PackageManager
import android.media.projection.MediaProjectionConfig
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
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

/** Makes the phone findable over Bluetooth for two minutes, so the Mac can pair with it for call audio. */
class FindableActivity : Activity() {
    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        if (b == null) begin()
    }

    /** Asked again: this closes a question that was still open, which must not count as a no. */
    override fun onNewIntent(i: Intent) { super.onNewIntent(i); setIntent(i); begin() }

    private var round = 1
    private fun begin() {
        round++
        val need = if (Build.VERSION.SDK_INT >= 31) arrayOf(Manifest.permission.BLUETOOTH_ADVERTISE, Manifest.permission.BLUETOOTH_CONNECT) else emptyArray()
        if (need.all { checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }) ask() else requestPermissions(need, round)
    }

    override fun onRequestPermissionsResult(r: Int, p: Array<out String>, g: IntArray) {
        if (r != round || g.isEmpty()) return
        if (g.all { it == PackageManager.PERMISSION_GRANTED }) ask() else done(false)
    }

    @SuppressLint("MissingPermission")
    private fun ask() {
        runCatching {
            @Suppress("DEPRECATION")
            startActivityForResult(Intent(BluetoothAdapter.ACTION_REQUEST_DISCOVERABLE).putExtra(BluetoothAdapter.EXTRA_DISCOVERABLE_DURATION, 120), round)
        }.onFailure { done(false) }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(r: Int, code: Int, data: Intent?) { if (r == round) done(code != RESULT_CANCELED) }

    @SuppressLint("MissingPermission")
    private fun done(ok: Boolean) {
        val name = if (ok) runCatching { getSystemService(BluetoothManager::class.java).adapter.name }.getOrNull().orEmpty() else ""
        val mac = intent.getStringExtra("mac")
        // Some phones hide again as soon as their Bluetooth settings screen comes back, so leave to the home screen instead.
        if (ok) runCatching { startActivity(Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
        Hub.links.firstOrNull { it.macName == mac }?.send(json("btReady", "ok" to ok, "name" to name))
        finish()
    }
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
