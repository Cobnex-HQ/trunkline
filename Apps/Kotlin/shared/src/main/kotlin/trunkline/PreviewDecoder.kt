package trunkline

import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

// A viewer has one visible preview. Keep only the newest waiting frame if views change rapidly.
class PreviewDecoder {
    private val worker = ThreadPoolExecutor(1, 1, 10, TimeUnit.SECONDS,
        ArrayBlockingQueue(1), { task -> Thread(task, "Trunkline JPEG").apply { isDaemon = true } },
        ThreadPoolExecutor.DiscardOldestPolicy()).apply { allowCoreThreadTimeOut(true) }

    fun decode(task: () -> Unit) = worker.execute(task)
}
