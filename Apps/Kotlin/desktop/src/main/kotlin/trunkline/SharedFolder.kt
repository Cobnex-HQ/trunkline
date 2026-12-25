package trunkline

import com.google.gson.JsonObject
import java.io.*
import java.nio.file.*
import java.util.*

/** One explicit, flat exchange folder. Never truncate or replace a local file. */
class SharedFolder(private val root: Path) : Closeable {
    private var id = ""
    private var temp: Path? = null
    private var target: Path? = null
    private var input: InputStream? = null
    private var output: OutputStream? = null
    private var offset = 0L
    private var total = 0L
    private fun leaf(name: String): Path {
        require(validLeaf(name))
        return root.resolve(name)
    }
    fun reply(frame: JsonObject): JsonObject? {
        val kind = frame.keySet().single()
        if (kind !in setOf("listFiles","beginUpload","uploadChunk","download","requestChunk","cancelFileTransfer")) return null
        return try {
            val b = frame[kind].asJsonObject
            // Apple sends a new barrier token, independent of the transfer UUID.
            // Acknowledge even if the last chunk won the race or the root went away.
            if (kind == "cancelFileTransfer") {
                val token = b["id"].asString
                UUID.fromString(token)
                close()
                return message("fileTransferCancelled", "id" to token)
            }
            require(root.toRealPath() == root)
            fun checkID() = require(id.isNotEmpty() && b["id"].asString.equals(id,true))
            fun begin() {
                require(id.isEmpty())
                id = UUID.randomUUID().toString()
                offset = 0
            }
            when (kind) {
                "listFiles" -> {
                    require(b["path"].asString.isEmpty())
                    val items = Files.newDirectoryStream(root).use { dir ->
                        dir.asSequence().filter { validLeaf(it.fileName.toString()) &&
                            Files.isRegularFile(it, LinkOption.NOFOLLOW_LINKS) && !Files.isHidden(it) }
                            .take(2001).map {
                                val name = it.fileName.toString()
                                Entry(name, name, false, Files.size(it))
                            }.toList()
                    }
                    require(items.size <= 2000)
                    message("fileList","path" to "", "entries" to items.sortedBy { it.name }.map {
                        mapOf("name" to it.name,"path" to it.path,"isDirectory" to false,"size" to it.size)
                    })
                }
                "beginUpload" -> {
                    begin()
                    total = b["size"].asLong.also { require(it in 0..MAX_FILE) }
                    target = leaf(b["name"].asString)
                    require(Files.notExists(target, LinkOption.NOFOLLOW_LINKS))
                    temp = Files.createTempFile(root,".trunkline-", ".part")
                    output = Files.newOutputStream(temp, StandardOpenOption.WRITE, LinkOption.NOFOLLOW_LINKS)
                    message("uploadReady","id" to id)
                }
                "uploadChunk" -> {
                    checkID()
                    require(offset == b["offset"].asLong)
                    val bytes = Base64.getDecoder().decode(b["bytes"].asString)
                    require(bytes.size <= BLOCK && offset + bytes.size <= total && (bytes.isNotEmpty() || total == 0L))
                    output!!.write(bytes)
                    offset += bytes.size
                    if (offset == total) {
                        output!!.close()
                        Files.move(temp!!, target!!)
                        temp = null
                        message("uploadComplete","id" to id).also { close() }
                    } else message("transferProgress","id" to id,"received" to offset,"total" to total)
                }
                "download" -> {
                    begin()
                    val file = leaf(b["path"].asString)
                    require(Files.isRegularFile(file, LinkOption.NOFOLLOW_LINKS) && !Files.isHidden(file))
                    total = Files.size(file).also { require(it in 0..MAX_FILE) }
                    input = Files.newInputStream(file, LinkOption.NOFOLLOW_LINKS)
                    message("downloadStarted","id" to id,"name" to file.fileName.toString(),"size" to total)
                }
                "requestChunk" -> {
                    checkID()
                    require(offset == b["offset"].asLong)
                    val bytes = ByteArray(minOf(total-offset, BLOCK.toLong()).toInt())
                    DataInputStream(input!!).readFully(bytes)
                    val start = offset
                    offset += bytes.size
                    message("downloadChunk","id" to id,"offset" to start,"bytes" to Base64.getEncoder().encodeToString(bytes),
                        "last" to (offset == total)).also { if (offset == total) close() }
                }
                else -> error("Unsupported file operation")
            }
        } catch (_: Exception) {
            close()
            message("operationError","_0" to "Transfer failed. Check the filename, size and shared folder.",
                "context" to mapOf("domain" to "files"))
        }
    }
    override fun close() {
        runCatching { input?.close() }
        runCatching { output?.close() }
        temp?.let { runCatching { Files.deleteIfExists(it) } }
        temp = null
        id = ""
        input = null
        output = null
    }
}
