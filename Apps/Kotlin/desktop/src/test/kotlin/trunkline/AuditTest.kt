package trunkline

import java.io.*
import java.nio.file.Files
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.net.*
import kotlin.test.*

class AuditTest {
    private val view = object: Viewer {
        override fun status(text: String, connected: Boolean) {}
        override fun ready(name: String, preview: Boolean, clicks: Boolean, files: Boolean) {}
        override fun directory(path: String, entries: List<Entry>) {}
        override fun picture(jpeg: ByteArray) {}
        override fun warning(text: String) {}
    }

    @Test fun onlyOneOutstandingPreviewWhenSwitchingTabs() {
        val done = CountDownLatch(2)
        val frames = java.util.concurrent.atomic.AtomicInteger()
        val source = object : Screen {
            override val size = java.awt.Dimension(2,2)
            override fun frame(): ByteArray { frames.incrementAndGet(); return byteArrayOf(1) }
            override fun click(x: Double, y: Double) {}
        }
        val dir = Files.createTempDirectory("trunkline-preview").toRealPath()
        try {
            Host(InetAddress.getByName("127.0.0.1"),source,false,{true},{},dir).use { host ->
                host.start()
                lateinit var client: Client
                val listener = object : Viewer by view {
                    override fun ready(name: String, preview: Boolean, clicks: Boolean, files: Boolean) {
                        client.preview()
                        client.preview()
                        client.list("")
                    }
                    override fun picture(jpeg: ByteArray) { done.countDown() }
                    override fun directory(path: String, entries: List<Entry>) { done.countDown() }
                }
                client = Client(listener) { it() }
                client.use {
                    it.start(host.link,host.passcode,"Test") { UUID.randomUUID() }
                    assertTrue(done.await(10,TimeUnit.SECONDS))
                    assertEquals(1,frames.get())
                }
            }
        } finally { dir.toFile().deleteRecursively() }
    }

    @Test fun cancellingDuringIdentityLoadPreventsAnOutboundConnection() {
        val entered = CountDownLatch(1)
        val proceed = CountDownLatch(1)
        ServerSocket(0,1,InetAddress.getByName("127.0.0.1")).use { listener ->
            listener.soTimeout = 1800
            val client = Client(view) { it() }
            client.start("trunkline://pair?host=127.0.0.1&port=${listener.localPort}&pin="+"ab".repeat(32),
                "test-passcode","Viewer") {
                entered.countDown()
                proceed.await(5,TimeUnit.SECONDS)
                UUID.randomUUID()
            }
            assertTrue(entered.await(3,TimeUnit.SECONDS))
            client.close()
            proceed.countDown()
            assertFailsWith<SocketTimeoutException> { listener.accept().close() }
        }
    }

    @Test fun wrongSizeUploadDoesNotSilentlyTruncateFile() {
        val sent = mutableListOf<String>()
        val transfers = Transfers({ sent.add(it.keySet().single()) }, {})
        transfers.upload("report",1,byteArrayOf(11,22).inputStream())
        runCatching { transfers.handle(message("uploadReady","id" to UUID.randomUUID().toString())) }
        assertFalse("uploadChunk" in sent)
    }

    @Test fun cancellationEchoesBarrierEvenIfTheTransferIsGone() {
        val root = Files.createTempDirectory("trunkline-cancel").toRealPath()
        try {
            SharedFolder(root).use { folder ->
                folder.reply(message("beginUpload","name" to "file","size" to 17))
                repeat(2) {
                    val token = UUID.randomUUID().toString().uppercase()
                    val reply = folder.reply(message("cancelFileTransfer","id" to token))!!
                    assertTrue(reply.has("fileTransferCancelled"), reply.toString())
                    assertEquals(token, reply["fileTransferCancelled"].asJsonObject["id"].asString)
                    assertTrue(root.toFile().list()!!.isEmpty())
                }
            }
        } finally { root.toFile().deleteRecursively() }
    }

    @Test fun unrelatedDesktopErrorDoesNotCancelAFile() {
        val transfer = Transfers({}, {})
        transfer.upload("document",1,byteArrayOf(42).inputStream())
        assertFalse(transfer.handle(message("operationError","_0" to "No capture",
            "context" to mapOf("domain" to "general"))))
        assertTrue(transfer.busy)
        transfer.handle(message("operationError","_0" to "No folder","context" to mapOf("domain" to "files")))
        assertFalse(transfer.busy)
    }

    @Test fun interruptedDownloadDoesNotPublishPartialBytes() {
        val sink = ByteArrayOutputStream()
        val transfer = Transfers({}, {})
        val id = UUID.randomUUID().toString()
        var result: Boolean? = null
        transfer.download("file",sink) { result = it }
        transfer.handle(message("downloadStarted","id" to id,"name" to "file","size" to 2))
        transfer.handle(message("downloadChunk","id" to id,"offset" to 0,"bytes" to "QQ==","last" to false))
        transfer.close()
        assertEquals(false,result)
        assertEquals(0,sink.size())
    }

    @Test fun failedDestinationDoesNotTakeDownTheSession() {
        val sink = object : OutputStream() {
            override fun write(byte: Int) { throw IOException("Out of space") }
        }
        val id = UUID.randomUUID().toString()
        val transfer = Transfers({}, {})
        var result: Boolean? = null
        transfer.download("file",sink) { result = it }
        transfer.handle(message("downloadStarted","id" to id,"name" to "file","size" to 1))
        transfer.handle(message("downloadChunk","id" to id,"offset" to 0,"bytes" to "QQ==","last" to true))
        assertEquals(false,result)
        assertFalse(transfer.busy)
    }

    @Test fun invalidLastFlagDoesNotWriteBytes() {
        val sink = ByteArrayOutputStream()
        val transfer = Transfers({}, {})
        val id = UUID.randomUUID().toString()
        transfer.download("file",sink) {}
        transfer.handle(message("downloadStarted","id" to id,"name" to "file","size" to 1))
        runCatching { transfer.handle(message("downloadChunk","id" to id,"offset" to 0,"bytes" to "QQ==","last" to false)) }
        transfer.close()
        assertEquals(0, sink.size())
    }

    @Test fun rejectsUnexpectedDownloadNameBeforeRequestingData() {
        val sent = mutableListOf<String>()
        val transfer = Transfers({ sent.add(it.keySet().single()) }, {})
        transfer.download("folder/report",ByteArrayOutputStream()) {}
        runCatching { transfer.handle(message("downloadStarted","id" to UUID.randomUUID().toString(),"name" to "different","size" to 1)) }
        transfer.close()
        assertFalse("requestChunk" in sent)
    }

    @Test fun closingWhilePickerIsOpenReleasesLateStreams() {
        val transfer = Transfers({}, {})
        transfer.close()
        var completed: Boolean? = null
        transfer.download("file",ByteArrayOutputStream()) { completed = it }
        assertEquals(false,completed)
        assertFalse(transfer.busy)
    }
}
