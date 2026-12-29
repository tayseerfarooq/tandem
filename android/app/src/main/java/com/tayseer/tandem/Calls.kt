package com.tayseer.tandem

import android.Manifest
import android.annotation.SuppressLint
import android.content.*
import android.net.Uri
import android.os.Bundle
import android.provider.CallLog
import android.provider.ContactsContract.CommonDataKinds.Phone
import android.provider.ContactsContract.PhoneLookup
import android.telecom.TelecomManager
import android.telephony.TelephonyManager
import org.json.JSONArray
import org.json.JSONObject

@SuppressLint("MissingPermission")   // every use is guarded by Hub.has()
@Suppress("DEPRECATION")             // the replacements are for default dialer apps, which this is not
class Calls(private val ctx: Context) {
    @Volatile var current: JSONObject? = null; private set
    private val telecom = ctx.getSystemService(TelecomManager::class.java)
    private var number = ""
    private var incoming = false
    private var last = TelephonyManager.EXTRA_STATE_IDLE

    val receiver = object : BroadcastReceiver() {
        override fun onReceive(c: Context, i: Intent) {
            val state = i.getStringExtra(TelephonyManager.EXTRA_STATE) ?: return
            // Android sends this twice; only the copy for apps with call-log access has the number.
            i.getStringExtra(TelephonyManager.EXTRA_INCOMING_NUMBER)?.takeIf { it.isNotEmpty() }?.let { number = it }
            when (state) {
                TelephonyManager.EXTRA_STATE_RINGING -> { incoming = true; publish("ringing") }
                TelephonyManager.EXTRA_STATE_OFFHOOK -> {
                    if (last == TelephonyManager.EXTRA_STATE_IDLE) incoming = false
                    publish("active")
                }
                else -> { current = null; Voice.stop(); Hub.broadcast(json("call", "state" to "idle")); number = "" }
            }
            last = state
        }
    }

    private fun publish(state: String) {
        val since = current?.takeIf { it.optString("state") == state }?.optLong("since") ?: System.currentTimeMillis()
        current = json("call", "state" to state, "number" to number, "name" to name(number), "incoming" to incoming, "since" to since)
            .also { Hub.broadcast(it) }
    }

    fun name(n: String): String {
        if (n.isEmpty() || !Hub.has(Manifest.permission.READ_CONTACTS)) return ""
        return runCatching {
            ctx.contentResolver.query(Uri.withAppendedPath(PhoneLookup.CONTENT_FILTER_URI, Uri.encode(n)),
                arrayOf(PhoneLookup.DISPLAY_NAME), null, null, null)?.use { if (it.moveToFirst()) it.getString(0) else null }
        }.getOrNull() ?: ""
    }

    fun answer() { if (Hub.has(Manifest.permission.ANSWER_PHONE_CALLS)) telecom.acceptRingingCall() }
    fun hangup() { if (Hub.has(Manifest.permission.ANSWER_PHONE_CALLS)) telecom.endCall() }

    fun dial(n: String, l: Link) {
        val clean = n.filter { it.isDigit() || it in "+*#" }
        val why = when {
            !Hub.has(Manifest.permission.CALL_PHONE) -> "Allow phone access in Tandem on the phone first."
            clean.isEmpty() -> "That isn't a phone number."
            // Star and hash codes can change forwarding or other SIM settings.
            clean.any { it in "*#" } -> "Service codes have to be dialled on the phone."
            else -> null
        }
        if (why != null) { l.send(json("error", "text" to why)); return }
        number = clean
        telecom.placeCall(Uri.fromParts("tel", clean, null), Bundle())
    }

    fun log(): JSONObject {
        val out = JSONArray()
        if (Hub.has(Manifest.permission.READ_CALL_LOG)) runCatching {
            ctx.contentResolver.query(CallLog.Calls.CONTENT_URI,
                arrayOf(CallLog.Calls.NUMBER, CallLog.Calls.CACHED_NAME, CallLog.Calls.TYPE, CallLog.Calls.DATE, CallLog.Calls.DURATION),
                null, null, CallLog.Calls.DATE + " DESC")?.use { c ->
                while (c.moveToNext() && out.length() < 60) out.put(JSONObject().put("number", c.getString(0) ?: "").put("name", c.getString(1) ?: "")
                    .put("type", c.getInt(2)).put("date", c.getLong(3)).put("secs", c.getLong(4)))
            }
        }
        return json("callLog", "items" to out)
    }

    /** Every contact with a number, for the Mac's Contacts list. */
    fun contacts(): JSONObject {
        val out = JSONArray()
        if (Hub.has(Manifest.permission.READ_CONTACTS)) runCatching {
            val seen = HashSet<String>()
            ctx.contentResolver.query(Phone.CONTENT_URI, arrayOf(Phone.DISPLAY_NAME, Phone.NUMBER, Phone.TYPE, Phone.LABEL, Phone.CONTACT_ID), null, null, Phone.SORT_KEY_PRIMARY)?.use { c ->
                while (c.moveToNext() && out.length() < 10_000) {
                    val num = c.getString(1)?.takeIf { it.isNotBlank() } ?: continue
                    // The same number is often stored once per account (Google, WhatsApp, SIM).
                    if (!seen.add(c.getString(4) + num.filter { it.isDigit() }.takeLast(10))) continue
                    out.put(JSONObject().put("name", c.getString(0) ?: num).put("number", num)
                        .put("kind", Phone.getTypeLabel(ctx.resources, c.getInt(2), c.getString(3)).toString()))
                }
            }
        }
        return json("allContacts", "items" to out)
    }

    fun search(q: String): JSONObject {
        val out = JSONArray()
        if (q.isNotBlank() && Hub.has(Manifest.permission.READ_CONTACTS)) runCatching {
            val seen = HashSet<String>()
            ctx.contentResolver.query(Uri.withAppendedPath(Phone.CONTENT_FILTER_URI, Uri.encode(q)),
                arrayOf(Phone.DISPLAY_NAME, Phone.NUMBER), null, null, Phone.DISPLAY_NAME)?.use { c ->
                while (c.moveToNext() && out.length() < 20) {
                    val num = c.getString(1) ?: continue
                    if (seen.add(num.filter { it.isDigit() })) out.put(JSONObject().put("name", c.getString(0) ?: num).put("number", num))
                }
            }
        }
        return json("contacts", "q" to q, "items" to out)
    }
}
