package trunkline

import java.awt.Dimension
import java.awt.image.BufferedImage
import java.io.*
import java.net.InetAddress
import java.util.*
import javax.imageio.ImageIO

private class Fixture : Screen {
    override val size = Dimension(240, 160)
    var hits = 0
    val jpeg = ByteArrayOutputStream().also {
        val image = BufferedImage(size.width, size.height, BufferedImage.TYPE_INT_RGB)
        val graphics = image.createGraphics()
        graphics.fillRect(0, 0, size.width, size.height)
        graphics.color = java.awt.Color.BLUE
        graphics.drawString("Trunkline test screen", 45, 80)
        graphics.dispose()
        check(ImageIO.write(image, "jpg", it))
    }.toByteArray()
    override fun frame() = jpeg
    override fun click(x: Double, y: Double) { check(x == .3 && y == .5); hits++ }
}

fun main(args: Array<String>) {
    val address = InetAddress.getByName("127.0.0.1")
    if ("--fixture" in args) {
        val dir = java.nio.file.Files.createTempDirectory("trunkline-fixture").toRealPath()
        try {
            Host(address, Fixture(), false, { true }, { println(it) }, dir).use { host ->
                println(host.link)
                println(host.passcode)
                host.start()
                Thread.sleep(240000)
            }
        } finally { dir.toFile().deleteRecursively() }
        return
    }
    for (allow in listOf(false, true)) {
        var approved = false
        val fixture = Fixture()
        Host(address, fixture, allow, { approved }, {}).use { host ->
            host.start()
            fun connect(link: String = host.link, password: String = host.passcode) =
                Channel.connect(Pairing.parse(link), password, "Test", UUID.randomUUID())
            check(runCatching { Pairing.parse(host.link + "&port=1") }.isFailure)
            check(runCatching { connect(host.link.substringBefore("pin=") + "pin=" + "0".repeat(64)) }.exceptionOrNull() is javax.net.ssl.SSLException)
            connect(password = "not-valid").use { check(it.receive().has("failure")) }
            connect().use { check(it.receive().has("failure")) }
            approved = true
            connect().use { ch ->
                val flags = ch.receive().getAsJsonObject("accepted").getAsJsonArray("fileFeatures").map { it.asString }
                check(PREVIEW in flags && "portableOnly" in flags && (POINTER in flags) == allow)
                fun click(x: Double) = ch.send(message("desktopClick", "x" to x, "y" to .5))
                click(.3)
                ch.send(message("requestDesktopImage"))
                val bytes = Base64.getDecoder().decode(ch.receive().getAsJsonObject("desktopImage")["_0"].asString)
                check(bytes.contentEquals(fixture.jpeg))
                click(1.1)
                click(.3)
                ch.send(message("ping"))
                check(ch.receive().has("pong"))
                check(fixture.hits == if (allow) 1 else 0)
            }
        }
    }
    check(runCatching { Frames.read(DataInputStream(ByteArrayInputStream(byteArrayOf(127,0,0,1)))) }.isFailure)
    println("Portable TLS, approval, frames and input checks passed")
}
