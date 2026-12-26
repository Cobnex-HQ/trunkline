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
}
