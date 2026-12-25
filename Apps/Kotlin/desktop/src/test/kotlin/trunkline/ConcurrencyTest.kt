package trunkline

import java.net.InetAddress
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.test.*

class ConcurrencyTest {
    @Test fun pingOvertakesBlockedCapture() {
        val entered = CountDownLatch(1)
        val release = CountDownLatch(1)
        val screen = object : Screen {
            override val size = java.awt.Dimension(8,8)
            override fun frame(): ByteArray {
                entered.countDown()
                release.await(3,TimeUnit.SECONDS)
                return byteArrayOf(1)
            }
            override fun click(x: Double,y: Double) {}
        }
        Host(InetAddress.getByName("127.0.0.1"),screen,false,{true},{}).use { host ->
            host.start()
            Channel.connect(Pairing.parse(host.link),host.passcode,"Test",UUID.randomUUID()).use { ch ->
                assertTrue(ch.receive().has("accepted"))
                ch.send(message("requestDesktopImage"))
                assertTrue(entered.await(3,TimeUnit.SECONDS))
                try {
                    ch.send(message("ping"))
                    assertTrue(ch.receive().has("pong"))
                } finally { release.countDown() }
                assertTrue(ch.receive().has("desktopImage"))
            }
        }
    }

    @Test fun stalledVideoDoesNotBlockAudioOrReplayBrokenGop() {
        val entered = CountDownLatch(1)
        val release = CountDownLatch(1)
        val audio = CountDownLatch(1)
        val recovered = CountDownLatch(1)
        val released = CountDownLatch(2)
        val seen = java.util.concurrent.CopyOnWriteArrayList<Int>()
        var requests = 0
        fun frame(i:Int) = Picture(4,4,byteArrayOf(),byteArrayOf(),i==0 || i==50,byteArrayOf(i.toByte()))
        val pipeline = MediaPipeline(video = {
            seen.add(it.data.first().toInt())
            if(seen.size==1) {
                entered.countDown()
                release.await(5,TimeUnit.SECONDS)
            } else recovered.countDown()
        }, audio = { audio.countDown() }, refresh = { requests++ }, drain = {},
            releaseVideo = { released.countDown() }, releaseAudio = { released.countDown() })
        try {
            pipeline.offer(frame(0))
            assertTrue(entered.await(2,TimeUnit.SECONDS))
            for(i in 1..50) pipeline.offer(frame(i))
            pipeline.offer(Sound(ByteArray(4)))
            assertTrue(audio.await(2,TimeUnit.SECONDS))
            assertEquals(1,requests)
            release.countDown()
            assertTrue(recovered.await(2,TimeUnit.SECONDS))
            assertEquals(listOf(0,50),seen.toList())
        } finally { release.countDown(); pipeline.close() }
        assertTrue(released.await(2,TimeUnit.SECONDS))
    }

    @Test fun slowPreviewReplacesObsoleteWork() {
        val decoder = PreviewDecoder()
        val entered = CountDownLatch(1)
        val release = CountDownLatch(1)
        val finished = CountDownLatch(1)
        val decoded = java.util.concurrent.CopyOnWriteArrayList<Int>()
        decoder.decode {
            entered.countDown()
            release.await(5,TimeUnit.SECONDS)
        }
        try {
            assertTrue(entered.await(2,TimeUnit.SECONDS))
            for (n in 1..50) decoder.decode {
                decoded.add(n)
                if (n == 50) finished.countDown()
            }
        } finally { release.countDown() }
        assertTrue(finished.await(2,TimeUnit.SECONDS))
        assertEquals(listOf(50),decoded.toList())
    }

    @Test fun slowSpeakerKeepsOnlyRecentAudioAndDoesNotBlockVideo() {
        val entered = CountDownLatch(1)
        val release = CountDownLatch(1)
        val finished = CountDownLatch(1)
        val rendered = CountDownLatch(1)
        val played = java.util.concurrent.CopyOnWriteArrayList<Int>()
        val pipeline = MediaPipeline(video = { rendered.countDown() }, audio = {
            val n = it.data[0].toInt()
            played.add(n)
            if (n == 0) {
                entered.countDown()
                release.await(5,TimeUnit.SECONDS)
            }
            if (n == 10) finished.countDown()
        }, refresh = {}, drain = {}, releaseVideo = {}, releaseAudio = {})
        try {
            pipeline.offer(Sound(ByteArray(9600)))
            assertTrue(entered.await(2,TimeUnit.SECONDS))
            for (n in 1..10) pipeline.offer(Sound(ByteArray(9600) { n.toByte() }))
            pipeline.offer(Picture(4,4,byteArrayOf(),byteArrayOf(),true,byteArrayOf(1)))
            assertTrue(rendered.await(2,TimeUnit.SECONDS))
            release.countDown()
            assertTrue(finished.await(2,TimeUnit.SECONDS))
            assertEquals(listOf(0,9,10),played.toList())
        } finally { release.countDown(); pipeline.close() }
    }
}
