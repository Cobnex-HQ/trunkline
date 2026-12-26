package trunkline

import java.io.File
import java.net.InetAddress
import java.util.Base64
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/** Loopback peer for MacDesktopTests. The test's private directory substitutes for the TLS control socket. */
object DatagramInterop {
    @JvmStatic fun main(args: Array<String>) {
        val root = File(args.single())
        val pictures = AtomicInteger()
        val sounds = AtomicInteger()
        val complete = CountDownLatch(1)
        MediaDatagrams(InetAddress.getByName("127.0.0.1"),
            { _, token -> File(root, "challenge").writeText(token.toString()) },
            { error("Unexpected missing reference") },
            { _, media ->
                when (media) {
                    is Picture -> {
                        check(media.key && media.data.size == 3004)
                        pictures.incrementAndGet()
                    }
                    is Sound -> {
                        check(media.opus && media.data.contentEquals(byteArrayOf(-4,-1,-2)))
                        sounds.incrementAndGet()
                    }
                    else -> error("Unexpected packet")
                }
                if (pictures.get() == 60 && sounds.get() == 50) complete.countDown()
            }, {}).use { lane ->
            File(root, "peer").writeText("${lane.id} ${lane.port}")
            val key = File(root, "key")
            repeat(3600) {
                if (!key.exists()) Thread.sleep(50)
                else {
                    lane.start(Base64.getDecoder().decode(key.readText()))
                    check(complete.await(10, TimeUnit.SECONDS))
                    File(root, "done").writeText("60 50")
                    return
                }
            }
            error("No test key")
        }
    }
}
