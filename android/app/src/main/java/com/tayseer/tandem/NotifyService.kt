package com.tayseer.tandem

import android.app.Notification
import android.app.RemoteInput
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.os.Bundle
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.util.Base64
import org.json.JSONObject
import java.io.ByteArrayOutputStream

/** Copies notifications to the Mac and sends replies back through the app that posted them. */
class NotifyService : NotificationListenerService() {
    companion object { @Volatile var live: NotifyService? = null }
    private val icons = HashMap<String, String>()
    private val seen = HashMap<String, Int>()          // key -> content hash, so progress updates don't repeat

    override fun onListenerConnected() { Hub.init(this); live = this; LinkService.wake(this); Hub.broadcast(Hub.status()) }
    override fun onListenerDisconnected() { live = null; Hub.broadcast(Hub.status()) }

    override fun onNotificationPosted(s: StatusBarNotification) {
        if (Hub.links.isEmpty()) return
        val m = pack(s, false) ?: return
        val hash = (m.getString("title") + "\u0000" + m.getString("text")).hashCode()
        synchronized(seen) { if (seen.put(s.key, hash) == hash) return; if (seen.size > 400) seen.clear() }
        Hub.broadcast(m)
    }

    override fun onNotificationRemoved(s: StatusBarNotification) {
        synchronized(seen) { seen.remove(s.key) }
        Hub.broadcast(json("notifGone", "key" to s.key))
    }

    fun sendAll(l: Link) = runCatching { activeNotifications.sortedBy { it.postTime }.forEach { s -> pack(s, true)?.let { l.send(it) } } }

    private fun pack(s: StatusBarNotification, old: Boolean): JSONObject? {
        val n = s.notification
        if (s.packageName == packageName || s.isOngoing || n.flags and Notification.FLAG_GROUP_SUMMARY != 0) return null
        if (n.category in listOf(Notification.CATEGORY_CALL, Notification.CATEGORY_TRANSPORT, Notification.CATEGORY_PROGRESS)) return null
        val x = n.extras
        val title = x.getCharSequence(Notification.EXTRA_TITLE)?.toString().orEmpty()
        val text = (x.getCharSequence(Notification.EXTRA_BIG_TEXT) ?: x.getCharSequence(Notification.EXTRA_TEXT))?.toString().orEmpty()
        if (title.isBlank() && text.isBlank()) return null
        val app = runCatching { packageManager.getApplicationLabel(packageManager.getApplicationInfo(s.packageName, 0)).toString() }.getOrDefault(s.packageName)
        return json("notif", "key" to s.key, "pkg" to s.packageName, "app" to app, "title" to title.take(200), "text" to text.take(1500),
            "time" to s.postTime, "icon" to icon(s.packageName), "canReply" to (replyAction(n) != null), "old" to old)
    }

    private fun icon(pkg: String): String = synchronized(icons) { icons.getOrPut(pkg) {
        runCatching {
            val bmp = Bitmap.createBitmap(96, 96, Bitmap.Config.ARGB_8888)
            packageManager.getApplicationIcon(pkg).run { setBounds(0, 0, 96, 96); draw(Canvas(bmp)) }
            Base64.encodeToString(ByteArrayOutputStream().also { bmp.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray(), Base64.NO_WRAP)
        }.getOrDefault("")
    } }

    private fun replyAction(n: Notification) = n.actions?.firstOrNull { a -> a.remoteInputs?.any { it.allowFreeFormInput } == true }

    fun reply(key: String, text: String) {
        val a = runCatching { activeNotifications.firstOrNull { it.key == key } }.getOrNull()?.notification?.let { replyAction(it) }
        if (a == null) { Hub.broadcast(json("error", "text" to "That conversation is no longer open for replies.")); return }
        val i = Intent()
        RemoteInput.addResultsToIntent(a.remoteInputs, i, Bundle().apply { a.remoteInputs.forEach { putCharSequence(it.resultKey, text) } })
        runCatching { a.actionIntent.send(this, 0, i) }.onFailure { Hub.broadcast(json("error", "text" to "The reply could not be sent.")) }
    }

    fun dismiss(key: String) = runCatching { cancelNotification(key) }
}
