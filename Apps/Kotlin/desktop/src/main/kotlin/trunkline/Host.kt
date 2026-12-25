package trunkline

import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate
import java.awt.*
import java.awt.event.InputEvent
import java.awt.image.BufferedImage
import java.io.*
import java.net.*
import java.security.SecureRandom
import java.util.concurrent.*
import java.util.concurrent.atomic.AtomicBoolean
import javax.imageio.ImageIO
import javax.net.ssl.*
import kotlin.concurrent.thread
import kotlin.random.asKotlinRandom

interface Screen {
    val size: Dimension
    fun frame(): ByteArray
    fun click(x: Double, y: Double)
}

class PrimaryScreen(private val device: GraphicsDevice = GraphicsEnvironment.getLocalGraphicsEnvironment().defaultScreenDevice) : Screen {
    private val robot = Robot(device)
    private val bounds = device.defaultConfiguration.bounds
    override val size: Dimension get() = bounds.size
    override fun frame(): ByteArray {
        check(device.defaultConfiguration.bounds == bounds && GraphicsEnvironment.getLocalGraphicsEnvironment().screenDevices.contains(device))
        val scale = minOf(1.0, 1440.0 / maxOf(size.width, size.height))
        val image = BufferedImage((size.width * scale).toInt(), (size.height * scale).toInt(), BufferedImage.TYPE_INT_RGB)
        val g = image.createGraphics()
        try {
            g.setRenderingHint(RenderingHints.KEY_INTERPOLATION, RenderingHints.VALUE_INTERPOLATION_BILINEAR)
            g.drawImage(robot.createScreenCapture(bounds), 0, 0, image.width, image.height, null)
        } finally { g.dispose() }
        return ByteArrayOutputStream().use { check(ImageIO.write(image, "jpg", it)); it.toByteArray() }
    }
    override fun click(x: Double, y: Double) {
        check(device.defaultConfiguration.bounds == bounds && GraphicsEnvironment.getLocalGraphicsEnvironment().screenDevices.contains(device))
        robot.mouseMove(bounds.x + (x * (bounds.width - 1)).toInt(), bounds.y + (y * (bounds.height - 1)).toInt())
        robot.mousePress(InputEvent.BUTTON1_DOWN_MASK)
        robot.mouseRelease(InputEvent.BUTTON1_DOWN_MASK)
    }
}

class Host(private val address: InetAddress, private val screen: Screen, private val clicks: Boolean,
           private val approve: (String) -> Boolean, private val report: (String) -> Unit, private val folder: java.nio.file.Path? = null) : Closeable {
    private val cert = HeldCertificate.Builder().commonName("Trunkline")
        .addSubjectAlternativeName(address.hostAddress).duration(24, TimeUnit.HOURS).build()
    private val credentials = HandshakeCertificates.Builder().heldCertificate(cert).build()
    private val server = credentials.sslContext().serverSocketFactory
        .createServerSocket(0, 2, address) as SSLServerSocket
    val link = "trunkline://pair?host=${address.hostAddress}&port=${server.localPort}&pin=${fingerprint(cert.certificate)}"
    val passcode = SecureRandom().let { rng -> (1..12).map { "ABCDEFGHJKMNPQRSTUVWXYZ23456789".random(rng.asKotlinRandom()) }.joinToString("") }
    @Volatile private var peer: SSLSocket? = null

    fun start() = thread(isDaemon = true, name = "Trunkline host") {
        var rejected = 0
        while (!server.isClosed) {
            val socket = try { server.accept() as SSLSocket } catch (_: IOException) { break }
            val files = folder?.let { SharedFolder(it) }
            peer = socket
            try {
                socket.use {
                    if (server.isClosed) return@use
                    socket.soTimeout = 12000
                    socket.startHandshake()
                    Channel(socket).use session@{ ch ->
                        val auth = ch.receive().getAsJsonObject("authenticate")
                        if (auth?.get("passcode")?.asString != passcode) {
                            rejected++
                            ch.send(message("failure", "_0" to "Incorrect connection passcode."))
                            return@session
                        }
                        val remote = socket.inetAddress.hostAddress
                        if (!approve(remote) || server.isClosed) {
                            ch.send(message("failure", "_0" to "Sharing declined on the host."))
                            return@session
                        }
                        rejected = 0
                        socket.soTimeout = 40000
                        report("Sharing with $remote")
                        val flags = mutableListOf(PREVIEW, "portableOnly")
                        if (files != null) flags += listOf(FILES, "cancellation")
                        if (clicks) flags += POINTER
                        ch.send(message("accepted", "name" to System.getProperty("os.name"),
                            "display" to mapOf("width" to screen.size.width, "height" to screen.size.height),
                            "fileFeatures" to flags))
                        var nextFrame = 0L
                        val shown = AtomicBoolean()
                        val pending = AtomicBoolean()
                        val capture = Executors.newSingleThreadExecutor { task ->
                            Thread(task, "Trunkline preview").apply { isDaemon = true }
                        }
                        try {
                            while (!server.isClosed) {
                                val request = ch.receive()
                                val reply = files?.reply(request)
                                when {
                                    reply != null -> ch.send(reply)
                                    request.has("ping") -> ch.send(message("pong"))
                                    request.has("listTerminals") -> ch.send(message("terminals", "_0" to emptyList<String>()))
                                    request.has("requestDesktopImage") -> {
                                        if (pending.compareAndSet(false, true)) capture.execute {
                                            try {
                                                val delay = nextFrame - System.nanoTime()
                                                if (delay > 0) TimeUnit.NANOSECONDS.sleep(delay)
                                                if (socket.isClosed || server.isClosed) return@execute
                                                nextFrame = System.nanoTime() + 150_000_000
                                                val data = java.util.Base64.getEncoder().encodeToString(screen.frame())
                                                // Accept the next request even if it arrives as send returns.
                                                pending.set(false)
                                                ch.send(message("desktopImage", "_0" to data))
                                                shown.set(true)
                                            } catch (_: Exception) { socket.close() }
                                        }
                                    }
                                    request.has("desktopClick") && clicks && shown.get() -> {
                                        val point = request.getAsJsonObject("desktopClick")
                                        val x = point["x"].asDouble
                                        val y = point["y"].asDouble
                                        if (!server.isClosed && x in 0.0..1.0 && y in 0.0..1.0) screen.click(x, y)
                                    }
                                }
                            }
                        } finally { capture.shutdownNow() }
                    }
                }
            } catch (_: Exception) {
                // One disconnected or malformed peer must not take down the listener.
            } finally {
                files?.close()
                peer = null
                if (rejected >= 5) {
                    close()
                    report("Sharing stopped after five rejected passcodes.")
                } else if (!server.isClosed) report("Waiting for approval requests")
            }
        }
    }
    override fun close() {
        server.close()
        peer?.close()
    }
}

fun privateNetwork(ip: Inet4Address): Boolean {
    val bytes = ip.address
    return Pairing.privateAddress(bytes[0].toInt() and 255, bytes[1].toInt() and 255)
}
