package trunkline

import java.io.Closeable
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.SocketTimeoutException
import java.nio.ByteBuffer
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import kotlin.concurrent.thread

/** Two adjacent video assemblies tolerate interleaving without delaying completed frames.
 * Audio stays independent and a missing video reference still requires a fresh IDR. */
internal class DatagramFrames(private val refresh: () -> Unit) {
    private class Track {
        var sequence = -1L
        var parts = arrayOfNulls<ByteArray>(0)
        var received = 0
    }
    private var video = Track()
    private var previous = Track()
    private val audio = Track()
    private var lastVideo = 0L
    private var waiting = true
    private var requested: Long? = null

    fun accept(bytes: ByteArray): Media? {
        val b = ByteBuffer.wrap(bytes)
        val sequence = b.long
        require(sequence > 0)
        val picture = sequence % 2 == 0L
        if (picture && (sequence <= lastVideo || sequence < video.sequence - 2)) return null
        if (!picture && sequence < audio.sequence) return null
        val index = b.short.toInt()
        val count = b.short.toInt()
        val bound = if (picture) LIMIT else 16387
        require(count in 1..((bound + 1159) / 1160) && index in 0 until count)
        require(b.remaining() in 1..1160 && (index == count - 1 || b.remaining() == 1160))
        require(index * 1160 + b.remaining() <= bound)
        val track = when {
            !picture -> audio
            sequence == video.sequence -> video
            sequence < video.sequence -> previous
            else -> {
                // Recycle the older slot. A gap of more than one frame
                // invalidates both incomplete assemblies.
                val spare = previous
                previous = video
                video = spare
                if (sequence - 2 != previous.sequence) previous.parts = emptyArray()
                video
            }
        }
        if (sequence != track.sequence) {
            track.sequence = sequence
            track.parts = arrayOfNulls(count)
            track.received = 0
        }
        if (track.parts.isEmpty()) return null
        require(count == track.parts.size)
        if (track.parts[index] != null) return null
        // Each decryption returns a unique array. Keep it until assembly so
        // fragmented frames do not allocate an extra copy per datagram.
        track.parts[index] = bytes
        if (++track.received != count) return null
        val body = ByteArray((count - 1) * 1160 + track.parts.last()!!.size - 12)
        track.parts.forEachIndexed { i, part -> part!!.copyInto(body, i * 1160, startIndex = 12) }
        track.parts = emptyArray()
        val frame = Media.parse(body)
        if (!picture) return frame as Sound
        require(frame is Picture)
        if (track === video) previous.parts = emptyArray()
        if (lastVideo + 2 != sequence) waiting = true
        lastVideo = sequence
        if (frame.key) {
            waiting = false
            requested = null
        }
        if (!waiting) return frame
        val now = System.nanoTime()
        if (requested?.let { now - it >= 500_000_000 } != false) {
            requested = now
            refresh()
        }
        return null
    }
}

/** The TLS control socket supplies both the peer address and a fresh per-stream key. */
internal class MediaDatagrams(
    private val peer: InetAddress,
    private val confirm: (UUID, UUID) -> Unit,
    private val refresh: () -> Unit,
    private val receive: (MediaDatagrams, Media) -> Unit,
    private val fallback: (UUID) -> Unit
) : Closeable {
    val id: UUID = UUID.randomUUID()
    private val socket = DatagramSocket(0)
    val port get() = socket.localPort
    private val started = AtomicBoolean()
    @Volatile var active = false
        private set

    fun start(key: ByteArray) {
        if (key.size != 32 || socket.isClosed || !started.compareAndSet(false, true)) return
        thread(isDaemon = true, name = "Trunkline UDP media") {
            try {
                val frames = DatagramFrames(refresh)
                val secret = SecretKeySpec(key, "AES")
                val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                socket.soTimeout = 500
                val buffer = ByteArray(1201)
                val packet = DatagramPacket(buffer, buffer.size)
                var lastProbe = System.nanoTime()
                var lastMedia = lastProbe
                var challenge: UUID? = null
                while (!socket.isClosed && System.nanoTime() - lastProbe < 3_500_000_000L) {
                    packet.length = buffer.size
                    try { socket.receive(packet) } catch (_: SocketTimeoutException) { continue }
                    if (packet.address != peer || packet.length !in 41..1200) continue
                    val data = try {
                        cipher.init(Cipher.DECRYPT_MODE, secret, GCMParameterSpec(128, buffer, 0, 12))
                        cipher.doFinal(buffer, 12, packet.length - 12)
                    } catch (_: java.security.GeneralSecurityException) { continue }
                    if (ByteBuffer.wrap(data).long == 0L) {
                        require(data.size == 44)
                        val token = UUID.fromString(String(data, 8, 36, Charsets.US_ASCII))
                        if (token == challenge) continue
                        challenge = token
                        lastProbe = System.nanoTime()
                        if (lastProbe - lastMedia > 3_500_000_000L) break
                        confirm(id, token)
                    } else {
                        val frame = frames.accept(data) ?: continue
                        if (frame is Picture) lastMedia = System.nanoTime()
                        active = true
                        receive(this, frame)
                    }
                }
            } catch (_: Exception) {
                // Keep the existing TLS media path on network changes or malformed input.
            } finally {
                val failed = !socket.isClosed
                close()
                if (failed) fallback(id)
            }
        }
    }
    override fun close() {
        active = false
        socket.close()
    }
}
