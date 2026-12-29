package com.tayseer.tandem

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.Path
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.provider.Settings
import android.util.DisplayMetrics
import android.util.Log
import android.view.KeyEvent
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import org.json.JSONObject

/** Turns the Mac's pointer and keyboard into gestures and text. Everything runs on the main thread. */
class ControlService : AccessibilityService() {
    companion object {
        @Volatile var live: ControlService? = null
        private var switchedOff = false          // while the app was running, so by the owner

        fun canStay(c: Context) = c.checkSelfPermission(android.Manifest.permission.WRITE_SECURE_SETTINGS) == PackageManager.PERMISSION_GRANTED

        /**
         * Some phones (Xiaomi) switch this service off whenever "clear all" closes the app. If the owner had it on and
         * allowed it over adb, switch it back on. Other apps' services are left as they are.
         */
        fun restore(c: Context) {
            if (live != null || switchedOff || !Hub.store.prefs.getBoolean("control", false) || !canStay(c)) return
            runCatching {
                val key = Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES
                val me = ComponentName(c, ControlService::class.java)
                val on = Settings.Secure.getString(c.contentResolver, key).orEmpty().split(':').filter { it.isNotBlank() }
                if (on.any { ComponentName.unflattenFromString(it) == me }) return
                Settings.Secure.putString(c.contentResolver, key, (on + me.flattenToString()).joinToString(":"))
                Settings.Secure.putInt(c.contentResolver, Settings.Secure.ACCESSIBILITY_ENABLED, 1)
                Log.i("Tandem", "control switched back on")
            }.onFailure { Log.w("Tandem", "could not switch control back on", it) }
        }
    }

    override fun onServiceConnected() { live = this; switchedOff = false; Hub.init(this); Hub.store.prefs.edit().putBoolean("control", true).apply(); LinkService.wake(this); Hub.broadcast(Hub.status()) }
    override fun onDestroy() {
        live = null; switchedOff = true; Hub.broadcast(Hub.status())
        // Still running a while later means the owner switched it off in Settings, not that the phone closed the app. Respect that.
        Hub.main.postDelayed({ if (live == null) Hub.store.prefs.edit().putBoolean("control", false).apply() }, 5_000)
        super.onDestroy()
    }
    override fun onAccessibilityEvent(e: AccessibilityEvent?) {}
    override fun onInterrupt() {}

    fun handle(type: String, m: JSONObject) {
        when (type) {
            "touch" -> touch(m.getInt("a"), m.getDouble("x").toFloat(), m.getDouble("y").toFloat())
            "text" -> type(m.getString("s"))
            "key" -> key(m.getString("k"))
        }
    }

    // ---- live touch: one finger, sent as a chain of short continued strokes

    private class Pt(val x: Float, val y: Float, val at: Long)
    private var stroke: GestureDescription.StrokeDescription? = null
    private val pending = ArrayList<Pt>()
    private var from: Pt? = null
    private var busy = false
    private var lift = false
    private var nextDown: Pt? = null

    private fun pt(nx: Float, ny: Float): Pt {
        val d = DisplayMetrics()
        @Suppress("DEPRECATION") getSystemService(WindowManager::class.java).defaultDisplay.getRealMetrics(d)
        return Pt(nx.coerceIn(0f, 1f) * (d.widthPixels - 1), ny.coerceIn(0f, 1f) * (d.heightPixels - 1), SystemClock.uptimeMillis())
    }

    private fun touch(a: Int, x: Float, y: Float) {
        val p = pt(x, y)
        when (a) {
            0 -> if (from == null) begin(p) else { lift = true; nextDown = p; pump() }
            1 -> if (from != null) { if (nextDown == null) { pending.add(p); pump() } }
            2 -> if (from != null) { if (nextDown == null) pending.add(p); lift = true; pump() }
        }
    }

    private fun begin(p: Pt) { from = p; pending.clear(); lift = false; stroke = null; send(Path().apply { moveTo(p.x, p.y) }, 10, true) }

    private fun pump() {
        if (busy || from == null) return
        if (pending.isEmpty() && !lift) return
        val start = from!!
        val path = Path().apply { moveTo(start.x, start.y); pending.forEach { lineTo(it.x, it.y) } }
        val end = pending.lastOrNull() ?: start
        // Same speed as the Mac pointer, capped so a pause never makes the finger lag.
        val ms = (end.at - start.at).coerceIn(8, 40)
        pending.clear(); from = end
        send(path, ms, !lift)
    }

    private fun send(path: Path, ms: Long, more: Boolean) {
        val s = stroke?.continueStroke(path, 0, ms, more) ?: GestureDescription.StrokeDescription(path, 0, ms, more)
        stroke = s; busy = true
        val ok = dispatchGesture(GestureDescription.Builder().addStroke(s).build(), object : GestureResultCallback() {
            override fun onCompleted(g: GestureDescription?) { busy = false; if (more) pump() else finish() }
            override fun onCancelled(g: GestureDescription?) { busy = false; finish() }
        }, null)
        if (!ok) { busy = false; finish() }
    }

    private fun finish() { from = null; stroke = null; lift = false; pending.clear(); nextDown?.let { nextDown = null; begin(it) } }

    /** Never leave a finger pressed when mirroring stops. */
    fun release() = Hub.main.post { if (from != null) { lift = true; pump() } }

    // ---- unlock: types the PIN the user just entered on the Mac. It is never stored or logged.

    private var unlocking = false

    fun unlock(pin: String, done: (Boolean, String) -> Unit) {
        if (!Hub.locked) return done(true, "")
        if (unlocking || pin.isEmpty()) return
        unlocking = true
        val end = { ok: Boolean, why: String -> unlocking = false; done(ok, why) }
        @Suppress("DEPRECATION")
        getSystemService(android.os.PowerManager::class.java).newWakeLock(android.os.PowerManager.SCREEN_BRIGHT_WAKE_LOCK or
            android.os.PowerManager.ACQUIRE_CAUSES_WAKEUP, "tandem:unlock").acquire(15_000)
        Hub.main.postDelayed({ openKeypad(pin, 0, end) }, 400)
    }

    private fun openKeypad(pin: String, tries: Int, end: (Boolean, String) -> Unit) {
        val all = nodes()
        val keys = pin.map { c -> all.firstOrNull { it.viewIdResourceName?.endsWith("/key$c") == true } ?: all.firstOrNull { it.isClickable && (it.text?.toString() == "$c" || it.contentDescription?.toString() == "$c") } }
        val field = all.firstOrNull { it.isPassword && it.isEditable }
        when {
            pin.all { it.isDigit() } && keys.all { it != null } -> press(keys.map { it!! }, 0, end)
            field != null -> {
                field.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, Bundle().apply { putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, pin) })
                if (Build.VERSION.SDK_INT >= 30) field.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id)
                check(0, end)
            }
            tries >= 4 -> end(false, "keypad")
            else -> {
                val asking = ConsentActivity.live
                if (asking != null) asking.unlockThenAsk()
                else {      // the lock screen itself is showing: swipe up to bring in the keypad
                    val d = DisplayMetrics()
                    @Suppress("DEPRECATION") getSystemService(WindowManager::class.java).defaultDisplay.getRealMetrics(d)
                    val x = d.widthPixels / 2f
                    dispatchGesture(GestureDescription.Builder().addStroke(GestureDescription.StrokeDescription(
                        Path().apply { moveTo(x, d.heightPixels * 0.8f); lineTo(x, d.heightPixels * 0.15f) }, 0, 180)).build(), null, null)
                }
                Hub.main.postDelayed({ if (Hub.locked) openKeypad(pin, tries + 1, end) else end(true, "") }, 900)
            }
        }
    }

    private fun press(keys: List<AccessibilityNodeInfo>, i: Int, end: (Boolean, String) -> Unit) {
        if (i < keys.size) { keys[i].performAction(AccessibilityNodeInfo.ACTION_CLICK); Hub.main.postDelayed({ press(keys, i + 1, end) }, 90); return }
        nodes().firstOrNull { it.viewIdResourceName?.endsWith("/key_enter") == true && it.isEnabled }?.performAction(AccessibilityNodeInfo.ACTION_CLICK)
        check(0, end)
    }

    /** One attempt only: a wrong PIN is reported, never retried, so this can't lock the phone out. */
    private fun check(n: Int, end: (Boolean, String) -> Unit) {
        Hub.main.postDelayed({ if (!Hub.locked) end(true, "") else if (n < 5) check(n + 1, end) else end(false, "wrong") }, 400)
    }

    private fun nodes(): List<AccessibilityNodeInfo> {
        val out = ArrayList<AccessibilityNodeInfo>()
        fun walk(n: AccessibilityNodeInfo?) { if (n == null || out.size > 1500) return; out.add(n); for (i in 0 until n.childCount) walk(n.getChild(i)) }
        windows.mapNotNull { it.root }.ifEmpty { listOfNotNull(rootInActiveWindow) }.forEach { walk(it) }
        return out
    }

    // ---- keyboard

    private fun type(s: String) {
        if (Build.VERSION.SDK_INT >= 33) inputMethod?.currentInputConnection?.let { it.commitText(s, 1, null); return }
        edit { t, a, b -> t.replaceRange(a, b, s) to a + s.length }
    }

    /** Older Android: rewrite the focused field through accessibility. */
    private fun edit(change: (String, Int, Int) -> Pair<String, Int>) {
        val n = findFocus(AccessibilityNodeInfo.FOCUS_INPUT) ?: return
        val old = if (n.isShowingHintText) "" else n.text?.toString() ?: ""
        val a = n.textSelectionStart.let { if (it in 0..old.length) it else old.length }
        val b = n.textSelectionEnd.let { if (it in 0..old.length) it else a }
        val (text, caret) = change(old, minOf(a, b), maxOf(a, b))
        n.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, Bundle().apply { putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text) })
        n.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, Bundle().apply {
            putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, caret); putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, caret)
        })
    }

    private fun key(k: String) {
        when (k) {
            "back" -> performGlobalAction(GLOBAL_ACTION_BACK)
            "home" -> performGlobalAction(GLOBAL_ACTION_HOME)
            "recents" -> performGlobalAction(GLOBAL_ACTION_RECENTS)
            "shade" -> performGlobalAction(GLOBAL_ACTION_NOTIFICATIONS)
            "lock" -> performGlobalAction(GLOBAL_ACTION_LOCK_SCREEN)
            else -> {
                val code = when (k) {
                    "enter" -> KeyEvent.KEYCODE_ENTER; "delete" -> KeyEvent.KEYCODE_DEL; "fdelete" -> KeyEvent.KEYCODE_FORWARD_DEL
                    "left" -> KeyEvent.KEYCODE_DPAD_LEFT; "right" -> KeyEvent.KEYCODE_DPAD_RIGHT
                    "up" -> KeyEvent.KEYCODE_DPAD_UP; "down" -> KeyEvent.KEYCODE_DPAD_DOWN; "tab" -> KeyEvent.KEYCODE_TAB
                    else -> return
                }
                if (Build.VERSION.SDK_INT >= 33) inputMethod?.currentInputConnection?.let { ic ->
                    val action = (inputMethod?.currentInputEditorInfo?.imeOptions ?: 0) and
                        (android.view.inputmethod.EditorInfo.IME_MASK_ACTION or android.view.inputmethod.EditorInfo.IME_FLAG_NO_ENTER_ACTION)
                    if (k == "enter" && action in 2..6) ic.performEditorAction(action)     // Go, Search, Send, Next, Done
                    else { ic.sendKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, code)); ic.sendKeyEvent(KeyEvent(KeyEvent.ACTION_UP, code)) }
                    return
                }
                when (k) {
                    "delete" -> edit { t, a, b -> if (a != b) t.removeRange(a, b) to a else if (a > 0) t.removeRange(a - 1, a) to a - 1 else t to 0 }
                    "enter" -> if (Build.VERSION.SDK_INT >= 30) findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
                        ?.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id)
                }
            }
        }
    }
}
