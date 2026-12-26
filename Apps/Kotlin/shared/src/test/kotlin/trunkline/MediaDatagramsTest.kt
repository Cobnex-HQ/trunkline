package trunkline

import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.nio.ByteBuffer
import java.util.UUID
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import javax.crypto.Cipher
import javax.crypto.spec.SecretKeySpec
import kotlin.test.*

class MediaDatagramsTest {
    private fun fragment(id: Long, index: Int, count: Int, bytes: ByteArray) =
        ByteBuffer.allocate(12 + bytes.size).putLong(id).putShort(index.toShort()).putShort(count.toShort()).put(bytes).array()

    private val keyframe = byteArrayOf(1,5,0,2,-48,0,1,0,1,103,104,0,0,0,2,101,11)
    private val delta = keyframe.copyOf().apply { this[15] = 65 }
    private val sound = byteArrayOf(4,3,-64,1)

    @Test fun fragmentedVideoCanReorderAndAudioDoesNotDependOnIt() {
        val frames = DatagramFrames { fail("No missing references") }
        val picture = keyframe.copyOf(2250)
        ByteBuffer.wrap(picture).putInt(11, picture.size - 15)
        val second = fragment(2,1,2,picture.copyOfRange(1160,2250))
        assertNull(frames.accept(second))
        assertNull(frames.accept(second))
        assertTrue((frames.accept(fragment(1,0,1,sound)) as Sound).opus)
        val first = fragment(2,0,2,picture.copyOf(1160))
        assertTrue((frames.accept(first) as Picture).key)
        assertNull(frames.accept(first))
        assertFalse((frames.accept(fragment(4,0,1,delta)) as Picture).key)
        assertNull(frames.accept(second))
    }

    @Test fun adjacentVideoFramesCanOverlapWithoutLosingAReference() {
        val frames = DatagramFrames { fail("Reordering should not require an IDR") }
        fun parts(id: Long, source: ByteArray): List<ByteArray> {
            val body = source.copyOf(1300)
            ByteBuffer.wrap(body).putInt(11, body.size - 15)
            return listOf(fragment(id,0,2,body.copyOf(1160)), fragment(id,1,2,body.copyOfRange(1160,body.size)))
        }
        val first = parts(2, keyframe)
        val next = parts(4, delta)
        assertNull(frames.accept(first[0]))
        assertNull(frames.accept(next[0]))
        assertTrue((frames.accept(first[1]) as Picture).key)
        assertFalse((frames.accept(next[1]) as Picture).key)
        assertNull(frames.accept(first[1]))
        assertNull(frames.accept(next[0]))
    }

    @Test fun newerKeyframeWinsWithoutWaitingForAnIncompleteOlderFrame() {
        val frames = DatagramFrames { fail("New IDR should supersede missing data") }
        assertNull(frames.accept(fragment(2,0,2,ByteArray(1160))))
        assertTrue((frames.accept(fragment(4,0,1,keyframe)) as Picture).key)
        assertNull(frames.accept(fragment(2,1,2,byteArrayOf(1))))
        assertFalse((frames.accept(fragment(6,0,1,delta)) as Picture).key)
    }

    @Test fun lossRequestsOneReferenceAndRejectsOversizeFrames() {
        var requests = 0
        val frames = DatagramFrames { requests++ }
        assertNotNull(frames.accept(fragment(2,0,1,keyframe)))
        assertNull(frames.accept(fragment(6,0,1,delta)))
        assertNull(frames.accept(fragment(8,0,1,delta)))
        assertEquals(1, requests)
        assertNotNull(frames.accept(fragment(10,0,1,keyframe)))
        assertFails { frames.accept(fragment(12,0,32767,delta)) }
        assertFails { frames.accept(fragment(13,2,2,sound)) }
        assertFails { frames.accept(fragment(14,0,2,delta)) }
    }

    @Test fun loopbackRequiresAuthenticatedPacketsAndFallsBackAfterProbeTimeout() {
        val events = LinkedBlockingQueue<String>()
        val peer = InetAddress.getByName("127.0.0.1")
        val key = ByteArray(32) { it.toByte() }
        MediaDatagrams(peer, { _, token -> events.add(token.toString()) }, {},
            { _, media -> events.add(if (media is Sound) "audio" else "video") },
            { events.add("fallback") }).use { lane ->
            lane.start(key)
            DatagramSocket().use { sender ->
                fun send(data: ByteArray, corrupt: Boolean = false) {
                    val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                    cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"))
                    val bytes = cipher.iv + cipher.doFinal(data)
                    if (corrupt) bytes[bytes.lastIndex]++
                    sender.send(DatagramPacket(bytes, bytes.size, peer, lane.port))
                }
                val token = UUID.randomUUID().toString()
                send(fragment(2,0,1,keyframe), true)
                send(ByteArray(8) + token.toByteArray())
                assertEquals(token, events.poll(2,TimeUnit.SECONDS))
                send(fragment(1,0,1,sound))
                assertEquals("audio", events.poll(2,TimeUnit.SECONDS))
                assertEquals("fallback", events.poll(5,TimeUnit.SECONDS))
                assertFalse(lane.active)
            }
        }
    }
}
