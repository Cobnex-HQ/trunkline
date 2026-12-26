package trunkline

import java.io.Closeable
import kotlin.concurrent.thread

/** One owner per device. Never call device code under a queue lock. */
class MediaPipeline(
    video: (Picture) -> Unit, audio: (Sound) -> Unit,
    private val refresh: () -> Unit,
    releaseVideo: () -> Unit, releaseAudio: () -> Unit
) : Closeable {
    private class Lane<T : Any>(
        name: String, consume: (T) -> Unit, release: () -> Unit,
        private val size: (T) -> Int
    ) {
        private val lock = Object()
        private val queue = ArrayDeque<T>()
        private var bytes = 0
        private var closed = false
        private var targetBytes = 0

        fun prime(target: Int) = synchronized(lock) { targetBytes = target }

        // The timed wait releases the queue lock. Producers and the video worker
        // keep running, and stop() wakes the audio worker immediately.
        private fun awaitReserve() {
            val deadline = System.nanoTime() + 40_000_000L
            while (!closed && bytes < targetBytes) {
                val left = deadline - System.nanoTime()
                if (left <= 0) break
                lock.wait(left / 1_000_000L, (left % 1_000_000L).toInt())
            }
            targetBytes = 0
        }

        init {
            thread(name = "Trunkline $name", isDaemon = true) {
                try {
                    while (true) {
                        val item = synchronized(lock) {
                            while (queue.isEmpty() && !closed) lock.wait()
                            if (!closed && targetBytes > 0) awaitReserve()
                            if (closed) return@thread
                            queue.removeFirst().also {
                                bytes -= size(it)
                                lock.notifyAll()
                            }
                        }
                        consume(item)
                    }
                } finally { release() }
            }
        }

        fun push(item: T, maxCount: Int, maxBytes: Int, dependent: Boolean) = synchronized(lock) {
            if (closed) return@synchronized true
            // Permit the consumer to take one queued reference on a brief scheduling burst.
            // A keyframe can supersede the whole queue without a wait.
            if (dependent && item is Picture && !item.key && queue.size >= maxCount) {
                lock.wait(8)
                if (closed) return@synchronized true
            }
            while (queue.size >= maxCount || bytes + size(item) > maxBytes) {
                if (dependent) {
                    queue.clear()
                    bytes = 0
                    return@synchronized false
                }
                if (queue.isEmpty()) return@synchronized false
                bytes -= size(queue.removeFirst())
            }
            queue.addLast(item)
            bytes += size(item)
            lock.notifyAll()
            true
        }

        fun stop() = synchronized(lock) {
            closed = true
            queue.clear()
            lock.notifyAll()
        }
    }

    private val pictures = Lane("video", video, releaseVideo, { it.data.size })
    private val samples = Lane("audio", audio, releaseAudio, { if(it.opus) 3840 else it.data.size })
    // One extra 20 ms packet of headroom after the sink runs dry. Ignore
    // repeated reports during the same stall to avoid accumulating delay.
    private var lastReserve: Long? = null
    internal fun reserveAudio(now: Long): Boolean {
        if (lastReserve?.let { now - it < 1_000_000_000L } == true) return false
        lastReserve = now
        samples.prime(2 * 3840)
        return true
    }
    fun audioUnderrun() { reserveAudio(System.nanoTime()) }

    private var recovering = false
    private var requestedAt = 0L
    @Volatile var recoveries = 0
        private set

    private fun requestReference() {
        val now = System.nanoTime()
        if (!recovering || now - requestedAt >= 500_000_000L) {
            requestedAt = now
            recoveries++
            recovering = true
            refresh()
        }
    }

    @Synchronized fun offer(frame: Media) {
        when (frame) {
            is Picture -> {
                if (recovering && !frame.key) { requestReference(); return }
                if (!pictures.push(frame, 2, 2 * LIMIT, true)) {
                    // A dropped reference invalidates all subsequent deltas until an IDR.
                    if (!frame.key) {
                        requestReference()
                        return
                    }
                    pictures.push(frame, 2, 2 * LIMIT, true)
                }
                recovering = false
            }
            is Sound -> samples.push(frame, 32, 19200, false) // 100 ms of stereo PCM
            is ConsoleBytes -> Unit
        }
    }

    override fun close() {
        pictures.stop()
        samples.stop()
    }
}
