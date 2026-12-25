package trunkline

import java.io.*
import java.net.*
import java.nio.file.Files
import kotlin.test.*
import com.google.gson.JsonObject

class TransferTest {
    @Test fun boundaries() {
        for (n in listOf(0, 1, BLOCK, BLOCK*2 + 7)) {
            val dir = Files.createTempDirectory("portable").toRealPath()
            try {
                val data = kotlin.random.Random.nextBytes(n)
                val queue = ArrayDeque<JsonObject>()
                val client = Transfers({queue.add(it)}, {})
                SharedFolder(dir).use { host ->
                    fun exchange() {
                        while (queue.isNotEmpty()) assertTrue(client.handle(host.reply(queue.removeFirst())!!))
                    }
                    client.upload("demo.bin", n.toLong(), data.inputStream())
                    exchange()
                    assertFalse(client.busy)
                    assertContentEquals(data, Files.readAllBytes(dir.resolve("demo.bin")))
                    val saved = ByteArrayOutputStream()
                    var ok = false
                    client.download("demo.bin", saved) { ok = it }
                    exchange()
                    assertTrue(ok)
                    assertContentEquals(data, saved.toByteArray())
                    for (bad in listOf("demo.bin", "../demo", "CON.txt", "test:alt", "a\\b", ".hidden")) {
                        assertTrue(host.reply(message("beginUpload","name" to bad,"size" to 0))!!.has("operationError"))
                    }
                    val start = host.reply(message("beginUpload","name" to "other","size" to 9))!!
                    val id = start["uploadReady"].asJsonObject["id"].asString
                    assertTrue(host.reply(message("uploadChunk","id" to id,"offset" to 2,"bytes" to "AA=="))!!.has("operationError"))
                    assertEquals(1,dir.toFile().list()!!.size)
                }
            } finally { dir.toFile().deleteRecursively() }
        }
    }
    @Test fun interruptedAndRacingUploads() {
        val dir = Files.createTempDirectory("portable").toRealPath()
        try {
            SharedFolder(dir).use { folder ->
                fun start(): String = folder.reply(message("beginUpload", "name" to "report.txt",
                    "size" to 2))!!["uploadReady"].asJsonObject["id"].asString
                fun chunk(id: String, offset: Int) = folder.reply(message("uploadChunk",
                    "id" to id,"offset" to offset,"bytes" to "QQ=="))!!
                val first = start()
                assertTrue(chunk(first,0).has("transferProgress"))
                assertTrue(folder.reply(message("cancelFileTransfer","id" to first.uppercase()))!!.has("fileTransferCancelled"))
                assertTrue(dir.toFile().list()!!.isEmpty())
                val second = start()
                assertTrue(chunk(first,0).has("operationError"))
                assertTrue(chunk(second,0).has("operationError"))
                val third = start()
                assertTrue(chunk(third,0).has("transferProgress"))
                val local = dir.resolve("report.txt")
                Files.writeString(local,"host copy")
                assertTrue(chunk(third,1).has("operationError"))
                assertEquals("host copy",Files.readString(local))
                assertEquals(1,dir.toFile().list()!!.size)
            }
        } finally { dir.toFile().deleteRecursively() }
    }
    @Test fun refusesSymlinks() {
        if (System.getProperty("os.name").startsWith("Windows")) return
        val dir = Files.createTempDirectory("portable").toRealPath()
        try {
            val local = dir.resolve(".private")
            Files.writeString(local, "hidden")
            Files.createSymbolicLink(dir.resolve("link"),local)
            SharedFolder(dir).use { folder ->
                val listing = folder.reply(message("listFiles","path" to ""))!!
                assertEquals(0,listing["fileList"].asJsonObject["entries"].asJsonArray.size())
                assertTrue(folder.reply(message("download","path" to "link"))!!.has("operationError"))
                assertTrue(folder.reply(message("download","path" to ".private"))!!.has("operationError"))
            }
        } finally { dir.toFile().deleteRecursively() }
    }
    @Test fun integrations() {
        assertEquals("SETDISPLAYCOUNT 2\u0000", WindowsDisplays.command(2).toString(Charsets.UTF_16LE))
        assertFails { WindowsDisplays.command(0) }
        assertEquals(listOf("stream","100.90.0.2","Desktop","--fps","60","--audio-config","stereo"),
            Streaming.command("100.90.0.2", false))
        assertFails { Streaming.command("--help",true) }
    }
    @Test fun vpn() {
        val pair = Pairing.parse("trunkline://pair?host=local&port=47995&pin=" + "ab".repeat(32))
        val route = pair.routed("100.72.1.2")
        assertEquals(pair.pin,route.pin)
        assertEquals(pair.port,route.port)
        assertEquals("100.72.1.2",route.host)
        assertFails { pair.routed("8.8.8.8") }
        assertFails { pair.routed("10.0.0.300") }
        for ((address, expected) in mapOf("100.64.0.1" to true, "100.127.255.254" to true, "100.128.0.1" to false,
            "192.168.1.2" to true, "8.8.8.8" to false)) assertEquals(expected,privateNetwork(InetAddress.getByName(address) as Inet4Address))
    }
}
