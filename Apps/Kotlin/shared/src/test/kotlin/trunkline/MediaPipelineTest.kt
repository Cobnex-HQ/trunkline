package trunkline

import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.test.*

class MediaPipelineTest {
    @Test fun audioRecoveryIsRateLimitedAndDoesNotWaitForeverForAnotherPacket() {
        val heard = CountDownLatch(1)
        val released = CountDownLatch(1)
        val pipeline = MediaPipeline(video = {}, audio = { heard.countDown() }, refresh = {},
            releaseVideo = {}, releaseAudio = { released.countDown() })
        try {
            assertTrue(pipeline.reserveAudio(0))
            assertFalse(pipeline.reserveAudio(999_999_999))
            assertTrue(pipeline.reserveAudio(1_000_000_000))
            pipeline.offer(Sound(byteArrayOf(1), opus = true))
            assertTrue(heard.await(1, TimeUnit.SECONDS))
        } finally { pipeline.close() }
        assertTrue(released.await(1, TimeUnit.SECONDS))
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
        }, audio = { audio.countDown() }, refresh = { requests++ },
            releaseVideo = { released.countDown() }, releaseAudio = { released.countDown() })
        try {
            pipeline.offer(frame(0))
            assertTrue(entered.await(2,TimeUnit.SECONDS))
            for(i in 1..3) pipeline.offer(frame(i))
            assertEquals(1,requests, "A third waiting delta must trigger recovery")
            for(i in 4..50) pipeline.offer(frame(i))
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
        }, refresh = {},  releaseVideo = {}, releaseAudio = {})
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
