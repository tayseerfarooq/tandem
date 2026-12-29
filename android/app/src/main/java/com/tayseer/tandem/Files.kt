package com.tayseer.tandem

import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Environment
import android.os.ParcelFileDescriptor
import android.provider.MediaStore
import android.webkit.MimeTypeMap
import org.json.JSONObject
import java.io.OutputStream
import java.nio.ByteBuffer
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread

class Files(private val ctx: Context) {
    private class Incoming(val uri: Uri, val out: OutputStream, val size: Long, var got: Long = 0)
    private val incoming = ConcurrentHashMap<Pair<Link, Int>, Incoming>()
    private val nextId = AtomicInteger(1)

    private fun cleanName(raw: String) =
        raw.replace(Regex("[\\\\/:*?\"<>|\\p{Cntrl}]"), "_").trim('.', ' ').take(120).ifBlank { "file" }

    fun begin(l: Link, m: JSONObject) {
        val name = cleanName(m.getString("name"))
        val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase()) ?: "application/octet-stream"
        val uri = ctx.contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, name); put(MediaStore.Downloads.MIME_TYPE, mime)
            put(MediaStore.Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/Tandem"); put(MediaStore.Downloads.IS_PENDING, 1)
        }) ?: return
        incoming[l to m.getInt("id")] = Incoming(uri, ctx.contentResolver.openOutputStream(uri)!!, m.getLong("size"))
    }

    fun chunk(l: Link, b: ByteArray) {
        val f = incoming[l to ByteBuffer.wrap(b).int] ?: return
        f.out.write(b, 4, b.size - 4); f.got += b.size - 4
    }

    fun end(l: Link, m: JSONObject) {
        val f = incoming.remove(l to m.getInt("id")) ?: return
        f.out.close()
        val ok = m.optBoolean("ok", true) && f.got == f.size
        if (ok) ctx.contentResolver.update(f.uri, ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }, null, null)
        else ctx.contentResolver.delete(f.uri, null, null)
        l.send(json("fileDone", "id" to m.getInt("id"), "ok" to ok))
    }

    /** A dropped connection must not leave half files behind. */
    fun drop(l: Link) = incoming.keys.filter { it.first === l }.forEach { k ->
        incoming.remove(k)?.let { runCatching { it.out.close() }; ctx.contentResolver.delete(it.uri, null, null) }
    }

    fun send(l: Link, name: String, fd: ParcelFileDescriptor) = thread(name = "file-send") {
        val id = nextId.getAndIncrement()
        var sent = 0L
        val ok = runCatching {
            l.send(json("file", "id" to id, "name" to name, "size" to fd.statSize))
            ParcelFileDescriptor.AutoCloseInputStream(fd).use { s ->
                val buf = ByteArray(64 * 1024)
                while (true) {
                    val n = s.read(buf); if (n < 0) break
                    if (!l.fileChunk(ByteBuffer.allocate(4 + n).putInt(id).put(buf, 0, n).array())) error("link closed")
                    sent += n
                }
            }
        }.isSuccess
        l.sendAfterFiles(json("fileEnd", "id" to id, "ok" to ok, "size" to sent))
    }
}
