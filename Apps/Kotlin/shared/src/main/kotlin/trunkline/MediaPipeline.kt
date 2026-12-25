package trunkline

import java.io.Closeable
import kotlin.concurrent.thread

/** One producer (the TLS reader), one owner per device. Never call device code under a queue lock. */
class MediaPipeline(
    video: (Picture) -> Unit, audio: (Sound) -> Unit,
    private val refresh: () -> Unit, drain: () -> Unit,
    releaseVideo: () -> Unit, releaseAudio: () -> Unit
) : Closeable {
    private class Lane<T : Any>(
        name: String, consume: (T) -> Unit, release: () -> Unit,
        private val size: (T) -> Int, drain: (() -> Unit)? = null
    ) {
        private val lock = Object()
        private val queue = ArrayDeque<T>()
        private var bytes = 0
        private var closed = false

        init {
            thread(name = "Trunkline $name", isDaemon = true) {
                try {
                    var polls = 0
                    while (true) {
                        val item = synchronized(lock) {
                            if (queue.isEmpty() && !closed) lock.wait(if (polls > 0) 6L else 0L)
                            if (closed) return@thread
                            queue.removeFirstOrNull()?.also { bytes -= size(it) }
                        }
                        if (item != null) {
                            consume(item)
                            if (drain != null) polls = 20
                        } else if (polls > 0) {
                            polls--
                            drain?.invoke()
                        }
                    }
                } finally { release() }
            }
        }

        fun push(item: T, maxCount: Int, maxBytes: Int, dependent: Boolean) = synchronized(lock) {
            if (closed) return@synchronized true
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
            lock.notify()
            true
        }

        fun stop() = synchronized(lock) {
            closed = true
            queue.clear()
            lock.notify()
        }
    }

    private val pictures = Lane("video", video, releaseVideo, { it.data.size }, drain)
    private val samples = Lane("audio", audio, releaseAudio, { it.data.size })
    private var recovering = false

    fun offer(frame: Media) {
        when (frame) {
            is Picture -> {
                if (recovering && !frame.key) return
                if (!pictures.push(frame, 6, 2 * LIMIT, true)) {
                    // A dropped reference invalidates all subsequent deltas until an IDR.
                    if (!frame.key) {
                        recovering = true
                        refresh()
                        return
                    }
                    pictures.push(frame, 6, 2 * LIMIT, true)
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
