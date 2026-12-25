package trunkline

import com.google.gson.JsonObject
import java.io.*
import java.util.*

const val BLOCK = 128 * 1024
const val MAX_FILE = 512L * 1024 * 1024
const val FILES = "portableFilesV1"
fun validLeaf(name: String) = name.length in 1..240 && !name.startsWith('.') &&
    name.none { it.isISOControl() || it in "/\\:*?\"<>|" } && name.last() !in ". " &&
    name.substringBefore('.').trim().uppercase() !in reservedNames
private val reservedNames = setOf("CON","AUX","PRN","NUL","CONIN$","CONOUT$") +
    (0..9).flatMap { listOf("COM$it", "LPT$it") }

class Transfers(private val send: (JsonObject) -> Unit, private val notify: (String) -> Unit) : Closeable {
    private var source: InputStream? = null
    private var sink: OutputStream? = null
    private var finish: ((Boolean) -> Unit)? = null
    private var id: String? = null
    private var offset = 0L
    private var total = 0L
    private var sentEmpty = false
    @Volatile private var closed = false
    private var requestedName: String? = null
    val busy get() = source != null || sink != null

    @Synchronized fun upload(name: String, size: Long, input: InputStream) {
        if (closed || busy || !validLeaf(name) || size !in 0..MAX_FILE) {
            input.close()
            return notify("Finish the current transfer or choose a valid file up to 512 MiB.")
        }
        total = size
        source = input
        send(message("beginUpload", "name" to name, "size" to size))
    }

    // Document providers can expose writes immediately. Keep partial content private
    // until the host has delivered the complete, validated file.
    @Synchronized fun download(path: String, output: OutputStream, complete: (Boolean) -> Unit) {
        if (closed || busy) {
            output.close()
            complete(false)
            return notify("A transfer is already running.")
        }
        val temp = try { java.nio.file.Files.createTempFile("trunkline-", ".part").toFile() }
        catch (e: IOException) { output.close(); complete(false); throw e }
        val stream = try { temp.outputStream() }
        catch (e: IOException) { temp.delete(); output.close(); complete(false); throw e }
        downloadStaged(path,stream) { verified ->
            var saved = false
            try {
                output.use { destination ->
                    if (verified) temp.inputStream().use { it.copyTo(destination) }
                }
                saved = verified
            } finally {
                temp.delete()
                complete(saved)
            }
        }
    }

    // The desktop file chooser already owns a same-directory staging file.
    @Synchronized fun downloadStaged(path: String, output: OutputStream, complete: (Boolean) -> Unit) {
        if (closed || busy) {
            output.close()
            complete(false)
            return notify("A transfer is already running.")
        }
        requestedName = path.substringAfterLast('/')
        sink = output
        finish = complete
        send(message("download","path" to path))
    }

    private fun next() {
        val length = minOf(BLOCK.toLong(),total-offset).toInt()
        require(length > 0 || total == 0L && !sentEmpty)
        val bytes = ByteArray(length)
        val input = DataInputStream(source!!)
        input.readFully(bytes)
        if (offset + length == total && input.read() != -1) throw IOException("File size changed")
        send(message("uploadChunk","id" to id!!,"offset" to offset,"bytes" to Base64.getEncoder().encodeToString(bytes)))
        offset += length
        sentEmpty = true
    }

    @Synchronized fun handle(frame: JsonObject): Boolean {
        return try {
            consume(frame)
        } catch (_: IOException) {
            if (busy) {
                send(message("cancelFileTransfer","id" to UUID.randomUUID().toString()))
                runCatching { reset(false) }
            }
            notify("Transfer failed. Check file access, size and available disk space.")
            true
        }
    }

    private fun consume(frame: JsonObject): Boolean {
        if (!busy) return false
        val kind = frame.keySet().single()
        val body = frame[kind].asJsonObject
        fun checkID() = require(id != null && body["id"].asString == id)
        when (kind) {
            "uploadReady", "downloadStarted" -> {
                require(id == null)
                id = body["id"].asString.also { UUID.fromString(it) }
                if (kind == "uploadReady") {
                    require(source != null)
                    next()
                } else {
                    require(sink != null && body["name"].asString == requestedName)
                    total = body["size"].asLong.also { require(it in 0..MAX_FILE) }
                    send(message("requestChunk", "id" to id!!, "offset" to offset))
                }
            }
            "transferProgress" -> {
                checkID()
                require(body["received"].asLong == offset && body["total"].asLong == total)
                next()
            }
            "uploadComplete" -> {
                checkID()
                require(source != null && offset == total && sentEmpty)
                reset(true)
                notify("Upload complete")
            }
            "downloadChunk" -> {
                checkID()
                require(body["offset"].asLong == offset)
                val bytes = Base64.getDecoder().decode(body["bytes"].asString)
                require(bytes.size <= BLOCK && offset + bytes.size <= total && (bytes.isNotEmpty() || total == 0L))
                require(body["last"].asBoolean == (offset + bytes.size == total))
                sink!!.write(bytes)
                offset += bytes.size
                if (offset == total) {
                    reset(true)
                    notify("Download complete")
                } else send(message("requestChunk","id" to id!!,"offset" to offset))
            }
            "operationError" -> {
                val domain = body["context"]?.takeIf { it.isJsonObject }?.asJsonObject?.get("domain")?.asString
                if (domain == null || domain == "files") reset(false)
                return false
            }
            else -> return false
        }
        if (busy) notify("Transferring $offset of $total bytes")
        return true
    }

    private fun reset(success: Boolean) {
        val callback = finish
        val input = source
        val output = sink
        requestedName = null
        source = null
        sink = null
        finish = null
        id = null
        offset = 0
        sentEmpty = false
        var done = false
        try { input?.close(); output?.close(); done = success }
        finally { callback?.invoke(done) }
    }
    @Synchronized override fun close() { closed = true; reset(false) }
}
