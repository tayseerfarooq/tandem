package com.tayseer.tandem

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.PendingIntent
import android.content.*
import android.net.Uri
import android.os.Build
import android.provider.Telephony.Sms
import android.telephony.SmsManager
import android.telephony.SubscriptionManager
import org.json.JSONArray
import org.json.JSONObject

/** Text messages (SMS). Read from the phone's own store, never copied anywhere else. */
@SuppressLint("MissingPermission")   // every use is guarded by Hub.has()
class Texts(private val ctx: Context) {
    val allowed get() = Hub.has(Manifest.permission.READ_SMS)

    /** The newest conversations, each with its last message. */
    fun list(): JSONObject {
        val threads = LinkedHashMap<Long, JSONObject>()
        val names = HashMap<String, String>()
        if (allowed) runCatching {
            ctx.contentResolver.query(Sms.CONTENT_URI, arrayOf(Sms.THREAD_ID, Sms.ADDRESS, Sms.BODY, Sms.DATE, Sms.TYPE, Sms.READ),
                "${Sms.TYPE} != ${Sms.MESSAGE_TYPE_DRAFT}", null, Sms.DATE + " DESC")?.use { c ->
                var seen = 0
                while (c.moveToNext() && seen++ < 5000) {
                    val id = c.getLong(0)
                    val unread = c.getInt(4) == Sms.MESSAGE_TYPE_INBOX && c.getInt(5) == 0
                    val t = threads[id] ?: run {
                        if (threads.size >= 200) return@run null
                        val number = c.getString(1) ?: ""
                        JSONObject().put("id", id).put("number", number).put("name", names.getOrPut(number) { Hub.calls.name(number) })
                            .put("text", (c.getString(2) ?: "").take(500)).put("date", c.getLong(3)).put("out", c.getInt(4) != Sms.MESSAGE_TYPE_INBOX).put("unread", 0)
                            .also { threads[id] = it }
                    } ?: continue
                    if (unread) t.put("unread", t.getInt("unread") + 1)
                }
            }
        }
        return json("texts", "ok" to allowed, "items" to JSONArray(threads.values))
    }

    /** The last messages of one conversation, oldest first. */
    fun thread(id: Long): JSONObject {
        val out = ArrayList<JSONObject>()
        if (allowed) runCatching {
            ctx.contentResolver.query(Sms.CONTENT_URI, arrayOf(Sms._ID, Sms.BODY, Sms.DATE, Sms.TYPE),
                "${Sms.THREAD_ID} = ? AND ${Sms.TYPE} != ${Sms.MESSAGE_TYPE_DRAFT}", arrayOf(id.toString()), Sms.DATE + " DESC")?.use { c ->
                while (c.moveToNext() && out.size < 300)
                    out.add(JSONObject().put("id", c.getLong(0)).put("text", c.getString(1) ?: "").put("date", c.getLong(2)).put("type", c.getInt(3)))
            }
        }
        return json("thread", "id" to id, "items" to JSONArray(out.reversed()))
    }

    /** Sends from the SIM. The phone's messaging app shows it too, because Android files it there. */
    fun send(number: String, text: String, key: String, thread: Long, l: Link) {
        fun reply(why: String?) = l.send(json("textSent", "key" to key, "ok" to (why == null), "why" to (why ?: "")))
        val to = number.filter { it.isDigit() || it == '+' }
        when {
            !Hub.has(Manifest.permission.SEND_SMS) -> return reply("Allow Messages in Tandem on the phone first.")
            to.count { it.isDigit() } < 3 || number.any { it.isLetter() || it in "*#" } -> return reply("Texts can't be sent to this sender.")
            text.isBlank() || text.length > 1500 -> return reply("That message is too long to send as a text.")
        }
        runCatching {
            val sms = manager(thread)
            val parts = sms.divideMessage(text)
            val action = "com.tayseer.tandem.SENT.$key"
            var left = parts.size
            var failed = false
            ctx.registerReceiver(object : BroadcastReceiver() {
                override fun onReceive(c: Context, i: Intent) {
                    if (resultCode != Activity.RESULT_OK) failed = true
                    if (--left > 0) return
                    runCatching { ctx.unregisterReceiver(this) }
                    reply(if (failed) "The phone couldn't send it. Check its signal and balance." else null)
                }
            }, IntentFilter(action), if (Build.VERSION.SDK_INT >= 33) Context.RECEIVER_NOT_EXPORTED else 0)
            val sent = ArrayList(parts.indices.map { PendingIntent.getBroadcast(ctx, it, Intent(action).setPackage(ctx.packageName), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_ONE_SHOT) })
            sms.sendMultipartTextMessage(to, null, parts, sent, null)
        }.onFailure { reply("The phone couldn't send it.") }
    }

    /** With two SIMs, answer from the one the conversation is on, else the one chosen for texts. */
    @Suppress("DEPRECATION")
    private fun manager(thread: Long): SmsManager {
        val used = runCatching {
            ctx.contentResolver.query(Sms.CONTENT_URI, arrayOf(Sms.SUBSCRIPTION_ID), "${Sms.THREAD_ID} = ?", arrayOf(thread.toString()), Sms.DATE + " DESC")
                ?.use { if (it.moveToFirst()) it.getInt(0) else -1 }
        }.getOrNull() ?: -1
        val active = runCatching { ctx.getSystemService(SubscriptionManager::class.java).activeSubscriptionInfoList.orEmpty().map { it.subscriptionId } }.getOrDefault(emptyList())
        val id = listOf(used, SubscriptionManager.getDefaultSmsSubscriptionId()).firstOrNull { it in active } ?: active.firstOrNull() ?: return SmsManager.getDefault()
        return if (Build.VERSION.SDK_INT >= 31) ctx.getSystemService(SmsManager::class.java).createForSubscriptionId(id) else SmsManager.getSmsManagerForSubscriptionId(id)
    }
}
