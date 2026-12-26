package trunkline

import com.google.gson.*
import java.io.*
import java.net.*
import java.security.*
import java.security.cert.X509Certificate
import java.util.*
import javax.net.ssl.*

const val PREVIEW = "portableDesktopV1"
const val POINTER = "portableClickV1"
const val LIMIT = 4 * 1024 * 1024

class Pairing private constructor(val host: String, val port: Int, val pin: String) {
    fun routed(vpn: String): Pairing {
        val address = vpn.trim()
        if (address.isEmpty()) return this
        val octets = address.split(".").map {
            val n = it.toInt()
            require(n in 0..255 && n.toString() == it)
            n
        }
        require(octets.size == 4 && privateAddress(octets[0],octets[1]))
        return Pairing(address,port,pin)
    }
    companion object {
        fun privateAddress(first: Int, second: Int) = first == 10 || first == 172 && second in 16..31 ||
            first == 192 && second == 168 || first == 100 && second in 64..127
        fun parse(link: String): Pairing {
            require(link.length <= 16384)
            val uri = URI(link.trim())
            require(uri.scheme == "trunkline" && uri.rawAuthority == "pair")
            val fields = mutableMapOf<String, String>()
            for (field in uri.rawQuery.orEmpty().split("&")) {
                val key = field.substringBefore('=')
                val value = URLDecoder.decode(field.substringAfter('=', ""), "UTF-8")
                require(fields.put(key, value) == null)
            }
            val host = fields.getValue("host")
            val port = fields.getValue("port").toInt()
            val pin = fields.getValue("pin").lowercase().replace(":", "")
            require(host.length in 1..253 && host.matches(Regex("[a-zA-Z0-9._:%-]+")))
            require(port in 1..65535 && pin.matches(Regex("[a-f0-9]{64}")))
            return Pairing(host, port, pin)
        }
    }
}

fun fingerprint(cert: X509Certificate) = MessageDigest.getInstance("SHA-256")
    .digest(cert.encoded).joinToString("") { "%02x".format(it) }

private class PinnedTrust(private val expected: String) : X509TrustManager {
    override fun getAcceptedIssuers() = emptyArray<X509Certificate>()
    override fun checkClientTrusted(chain: Array<X509Certificate>, authType: String): Unit =
        throw java.security.cert.CertificateException()
    override fun checkServerTrusted(chain: Array<X509Certificate>, authType: String) {
        if (chain.isEmpty() || fingerprint(chain.first()) != expected)
            throw java.security.cert.CertificateException("Unexpected host certificate")
    }
}

private val wireJson = Gson()

fun message(kind: String, vararg fields: Pair<String, Any>): JsonObject {
    val body = JsonObject()
    fields.forEach { (key, value) -> body.add(key, wireJson.toJsonTree(value)) }
    return JsonObject().apply { add(kind, body) }
}

object Frames {
    fun read(input: DataInputStream): JsonObject {
        val n = input.readInt()
        require(n in 3..LIMIT && input.readUnsignedByte() == 0) { "Invalid control frame" }
        val bytes = ByteArray(n - 1)
        input.readFully(bytes)
        return JsonParser.parseString(String(bytes, Charsets.UTF_8)).asJsonObject.also { require(it.size() == 1) }
    }
    fun write(out: DataOutputStream, value: JsonObject) {
        val bytes = value.toString().toByteArray()
        require(bytes.size < LIMIT)
        out.writeInt(bytes.size + 1)
        out.writeByte(0)
        out.write(bytes)
        out.flush()
    }
}

class Channel(private val socket: SSLSocket) : Closeable {
    private val input = DataInputStream(BufferedInputStream(socket.inputStream))
    private val output = DataOutputStream(BufferedOutputStream(socket.outputStream))
    fun receive() = Frames.read(input)
    fun receiveEvent(): Any {
        val n=input.readInt()
        require(n in 3..LIMIT)
        val data=ByteArray(n)
        input.readFully(data)
        if(data[0].toInt()!=0) return Media.parse(data)
        return JsonParser.parseString(String(data,1,n-1,Charsets.UTF_8)).asJsonObject.also { require(it.size()==1) }
    }
    @Synchronized fun send(value: JsonObject) = Frames.write(output, value)
    override fun close() = socket.close()

    companion object {
        fun connect(pair: Pairing, passcode: String, device: String, identity: UUID,
                    track: (SSLSocket) -> Boolean = { true }): Channel {
            require(passcode.toByteArray().size in 8..64) { "Enter the connection passcode." }
            return pinned(pair,35000,track) { channel ->
                val digest = java.nio.ByteBuffer.wrap(MessageDigest.getInstance("SHA-256").digest(identity.toString().toByteArray()))
                val claim = mapOf("id" to UUID(digest.long, digest.long).toString(),
                    "secret" to identity.toString(), "name" to device, "receivesAwayTicket" to false)
                channel.send(message("authenticate", "passcode" to passcode, "device" to claim))
            }
        }
        fun media(pair:Pairing, token:UUID, track:(SSLSocket)->Boolean):Channel =
            pinned(pair,2500,track) { channel ->
                channel.send(message("attachMedia","token" to token.toString()))
                require(channel.receive().has("pong"))
            }

        private fun pinned(pair:Pairing, timeout:Int, track:(SSLSocket)->Boolean, hello:(Channel)->Unit):Channel {
            val ctx = SSLContext.getInstance("TLS")
            ctx.init(null, arrayOf(PinnedTrust(pair.pin)), SecureRandom())
            val socket = ctx.socketFactory.createSocket() as SSLSocket
            try {
                if (!track(socket)) throw InterruptedIOException("Connection cancelled")
                socket.tcpNoDelay = true
                socket.soTimeout = timeout
                socket.enabledProtocols = socket.supportedProtocols.filter { it in listOf("TLSv1.2","TLSv1.3") }.toTypedArray()
                socket.connect(InetSocketAddress(pair.host, pair.port), minOf(9000,timeout))
                socket.startHandshake()
                if (!track(socket)) throw InterruptedIOException("Connection cancelled")
                val result = Channel(socket)
                hello(result)
                socket.soTimeout = 35000
                return result
            } catch (e: Exception) {
                socket.close()
                throw e
            }
        }
    }
}

data class Entry(val name: String, val path: String, val folder: Boolean, val size: Long)
interface Viewer {
    fun wantsMediaChannel() = false
    fun capabilities(flags:Set<String>) {}
    fun event(frame:JsonObject) {}
    fun media(frame:Media) {}
    fun latency(ms:Long) {}
    fun networkLost(text:String) = status(text,false)
    fun status(text: String, connected: Boolean)
    fun ready(name: String, preview: Boolean, clicks: Boolean, files: Boolean)
    fun directory(path: String, entries: List<Entry>)
    fun picture(jpeg: ByteArray)
    fun warning(text: String)
    fun previewFailed(text: String) = warning(text)
}

/** One in-flight frame at a time. UI supplies the dispatcher and closes sessions on exit. */
class Client(private val view: Viewer, private val ui: (() -> Unit) -> Unit) : Closeable {
    @Volatile private var channel: Channel? = null
    @Volatile private var closed = false
    @Volatile private var transport: SSLSocket? = null
    @Volatile private var mediaSocket: SSLSocket? = null
    @Volatile private var mediaChannel: Channel? = null
    @Volatile private var datagrams: MediaDatagrams? = null
    val udpActive get() = datagrams?.active == true
    private fun stopUDP() {
        val old = datagrams
        datagrams = null
        old?.close()
    }

    fun openStream(frame: JsonObject, udp: Boolean) {
        try {
            writer.execute {
                stopUDP()
                val peer = transport?.inetAddress
                if (udp && peer != null && !closed) {
                    val lane = runCatching {
                        MediaDatagrams(peer,
                            { id, token -> enqueue(message("confirmDatagrams", "id" to id, "challenge" to token)) },
                            { enqueue(message("requestKeyframe")) },
                            { source, media ->
                                if (!closed && channel != null && datagrams === source) view.media(media)
                            },
                            { id -> enqueue(message("disableDatagrams", "id" to id)) })
                    }.getOrNull()
                    if (lane != null) {
                        datagrams = lane
                        if (closed || channel == null) { stopUDP(); return@execute }
                        frame.getAsJsonObject("openPortableStream").apply {
                            addProperty("udpPort", lane.port)
                            addProperty("udpID", lane.id.toString())
                        }
                    }
                }
                send(frame)
            }
        } catch (_: java.util.concurrent.RejectedExecutionException) { }
    }
    val isolated get() = mediaChannel != null
    private fun openMedia(pair:Pairing, ticket:UUID) {
        val lane = try {
            Channel.media(pair,ticket) { mediaSocket=it; !closed && channel!=null }
        } catch (_:Exception) { mediaSocket=null; return }
        mediaChannel=lane
        kotlin.concurrent.thread(isDaemon=true,name="Trunkline media reader") {
            try {
                lane.use {
                    while(!closed && channel!=null) {
                        when(val event=it.receiveEvent()) {
                            is Picture, is Sound -> if(!closed && channel!=null) view.media(event as Media)
                            is JsonObject -> require(event.has("pong"))
                            else -> break
                        }
                    }
                }
            } catch (_:Exception) {
                // The host falls back to the authenticated primary connection on EOF.
            } finally {
                mediaChannel=null
                mediaSocket=null
                // The host requests an IDR on fallback, even if media was still idle.
            }
        }
    }
    private val awaitingImage = java.util.concurrent.atomic.AtomicBoolean()
    private val writer = java.util.concurrent.Executors.newSingleThreadScheduledExecutor()
    private fun deliver(block: Viewer.() -> Unit) = ui { if (!closed) view.block() }
    private val transfers = Transfers(::enqueue) { text -> deliver { warning(text) } }
    fun upload(name: String, size: Long, stream: InputStream) {
        if (closed) stream.close() else transfers.upload(name, size, stream)
    }
    fun downloadStaged(path: String, stream: OutputStream, complete: (Boolean) -> Unit) {
        if (closed) { stream.close(); complete(false) } else transfers.downloadStaged(path, stream, complete)
    }
    fun download(path: String, stream: OutputStream, complete: (Boolean) -> Unit) {
        if (closed) { stream.close(); complete(false) } else transfers.download(path, stream, complete)
    }
    fun start(link: String, password: String, label: String, vpn: String = "", identityFor: (String) -> UUID) {
        kotlin.concurrent.thread(isDaemon = true, name = "Trunkline reader") {
            var reason = "Disconnected"
            var recoverable=false
            try {
                val pair = try { Pairing.parse(link).routed(vpn) } catch (_: Exception) {
                    throw IllegalArgumentException("Paste the full Trunkline pairing link.")
                }
                val identity = identityFor(pair.pin)
                if (closed) return@thread
                recoverable=true
                Channel.connect(pair, password, label, identity) { socket ->
                    transport = socket
                    !closed
                }.use { socket ->
                    channel = socket
                    if (closed) return@thread
                    val response = socket.receive()
                    if (response.has("failure")) {
                        recoverable=false
                        reason = response["failure"].asJsonObject["_0"].asString.take(220)
                        return@thread
                    }
                    val accepted = response.getAsJsonObject("accepted") ?: error("Unexpected reply")
                    val flags = accepted.getAsJsonArray("fileFeatures")?.map { it.asString }.orEmpty()
                    val name = accepted["name"].asString.take(100)
                    fun announce() = deliver {
                        capabilities(flags.toSet())
                        ready(name, PREVIEW in flags, POINTER in flags, "portableOnly" !in flags || FILES in flags)
                    }
                    val negotiate = java.util.concurrent.atomic.AtomicBoolean(
                        view.wantsMediaChannel() && "mediaChannelV1" in flags)
                    if(negotiate.get()) {
                        socket.send(message("requestMediaChannel"))
                        writer.schedule({
                            if(channel!=null && negotiate.compareAndSet(true,false)) announce()
                        },3,java.util.concurrent.TimeUnit.SECONDS)
                    } else announce()
                    val ping=java.util.concurrent.atomic.AtomicLong()
                    writer.scheduleAtFixedRate({ ping.set(System.nanoTime()); send(message("ping")) }, 10, 10, java.util.concurrent.TimeUnit.SECONDS)
                    while (!closed) {
                        val packet = socket.receiveEvent()
                        if (packet is Media) {
                            if (packet is ConsoleBytes) deliver { media(packet) }
                            else if (!closed && mediaChannel==null) view.media(packet)
                            continue
                        }
                        val frame = packet as JsonObject
                        if (frame.has("datagramKey")) {
                            val offer = frame.getAsJsonObject("datagramKey")
                            val lane = datagrams
                            if (lane != null && offer["id"].asString.equals(lane.id.toString(), true)) {
                                val encoded = offer["key"].asString
                                if (encoded.length == 44) lane.start(java.util.Base64.getDecoder().decode(encoded))
                            }
                            continue
                        }
                        if(frame.has("mediaTicket")) {
                            if(negotiate.compareAndSet(true,false)) {
                                val token=runCatching { UUID.fromString(frame.getAsJsonObject("mediaTicket")["token"].asString) }.getOrNull()
                                if(token!=null) openMedia(pair,token)
                                announce()
                            }
                            continue
                        }
                        if (transfers.handle(frame)) continue
                        when {
                            frame.has("fileList") -> {
                                val list = frame.getAsJsonObject("fileList")
                                val entries = list.getAsJsonArray("entries").map {
                                    val f = it.asJsonObject
                                    Entry(f["name"].asString, f["path"].asString, f["isDirectory"].asBoolean, f["size"].asLong)
                                }
                                deliver { directory(list["path"].asString, entries) }
                            }
                            frame.has("desktopImage") -> {
                                if (!awaitingImage.compareAndSet(true, false)) continue
                                val data = Base64.getDecoder().decode(frame.getAsJsonObject("desktopImage")["_0"].asString)
                                deliver { picture(data) }
                            }
                            frame.has("operationError") -> {
                                val body = frame.getAsJsonObject("operationError")
                                val text = body["_0"].asString.take(220)
                                val domain = body["context"]?.takeIf { it.isJsonObject }?.asJsonObject?.get("domain")?.asString
                                if (domain == "general" && awaitingImage.compareAndSet(true, false))
                                    deliver { previewFailed(text) }
                                else deliver { warning(text) }
                            }
                            frame.has("ping") -> send(message("pong"))
                            frame.has("pong") -> {
                                mediaChannel?.let { lane ->
                                    runCatching { lane.send(message("ping")) }.onFailure { runCatching { lane.close() } }
                                }
                                val ms=(System.nanoTime()-ping.get())/1000000
                                deliver { latency(ms) }
                            }
                            else -> deliver { event(frame) }
                        }
                    }
                }
            } catch (_: SSLException) {
                recoverable=false
                reason = "Host identity or TLS verification failed. Check the pairing link."
            } catch (_: IllegalArgumentException) {
                recoverable=false
                reason = "Check the pairing link, passcode and host version."
            } catch (_: Exception) {
                reason = "Connection closed. Check sharing and local network access."
            } finally {
                stopUDP()
                transport = null
                channel = null
                runCatching { mediaSocket?.close() }
                closedByPeer()
                writer.shutdownNow()
                deliver { if(recoverable) networkLost(reason) else status(reason,false) }
            }
        }
    }
    private fun closedByPeer() { runCatching { transfers.close() } }
    private fun send(value: JsonObject) {
        try { channel?.send(value) } catch (_: IOException) { channel?.close() }
    }
    fun request(frame:JsonObject) = enqueue(frame)
    fun list(path: String) = enqueue(message("listFiles", "path" to path))
    fun preview() {
        if (!closed && awaitingImage.compareAndSet(false, true)) enqueue(message("requestDesktopImage"))
    }
    fun click(x: Double, y: Double) {
        if (x in 0.0..1.0 && y in 0.0..1.0) enqueue(message("desktopClick", "x" to x, "y" to y))
    }
    private fun enqueue(value: JsonObject) {
        try { writer.execute {
            if (value.has("stopStream")) stopUDP()
            send(value)
        } } catch (_: java.util.concurrent.RejectedExecutionException) { }
    }
    override fun close() {
        closed = true
        stopUDP()
        writer.shutdownNow()
        val active = transport
        kotlin.concurrent.thread(isDaemon = true) {
            runCatching { mediaSocket?.close() }
            runCatching { active?.close() }
            closedByPeer()
        }
    }
}
