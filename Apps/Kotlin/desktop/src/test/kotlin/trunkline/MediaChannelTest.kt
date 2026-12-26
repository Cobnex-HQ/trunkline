package trunkline

import java.io.DataOutputStream
import java.net.InetAddress
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLSocket
import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate
import kotlin.test.*

class MediaChannelTest {
    @Test fun secondaryLaneCarriesAudioAndRejectionKeepsAuthenticatedControl() {
        for (accept in listOf(true,false)) {
            val cert=HeldCertificate.Builder().commonName("Fixture").build()
            val credentials=HandshakeCertificates.Builder().heldCertificate(cert).build()
            val address=InetAddress.getByName("127.0.0.1")
            credentials.sslContext().serverSocketFactory.createServerSocket(0,2,address).use { server ->
                server.soTimeout=5000
                val ready=CountDownLatch(1)
                val audio=CountDownLatch(1)
                val view=object:Viewer {
                    override fun wantsMediaChannel()=true
                    override fun status(text:String,connected:Boolean) {}
                    override fun warning(text:String) {}
                    override fun ready(name:String,preview:Boolean,clicks:Boolean,files:Boolean) { ready.countDown() }
                    override fun directory(path:String,entries:List<Entry>) {}
                    override fun picture(jpeg:ByteArray) {}
                    override fun media(frame:Media) {
                        if(frame is Sound && frame.opus) audio.countDown()
                    }
                }
                val link="trunkline://pair?host=127.0.0.1&port=${server.localPort}&pin=${fingerprint(cert.certificate)}"
                Client(view) { it() }.use { client ->
                    client.start(link,"test-password","Android") { UUID.randomUUID() }
                    val primary=server.accept() as SSLSocket
                    primary.soTimeout=5000
                    Channel(primary).use { control ->
                        assertTrue(control.receive().has("authenticate"))
                        control.send(message("accepted","name" to "Mac","fileFeatures" to listOf("mediaChannelV1")))
                        assertTrue(control.receive().has("requestMediaChannel"))
                        val token=UUID.randomUUID().toString()
                        control.send(message("mediaTicket","token" to token))
                        val lane=server.accept() as SSLSocket
                        lane.soTimeout=5000
                        Channel(lane).use { peer ->
                            assertEquals(token,peer.receive()["attachMedia"].asJsonObject["token"].asString)
                            peer.send(message(if(accept) "pong" else "failure"))
                            assertTrue(ready.await(5,TimeUnit.SECONDS))
                            assertEquals(accept,client.isolated)
                            val out=DataOutputStream((if(accept) lane else primary).outputStream)
                            out.writeInt(4)
                            out.write(byteArrayOf(4,3,-64,1))
                            out.flush()
                            assertTrue(audio.await(5,TimeUnit.SECONDS))
                            control.send(message("ping"))
                            assertTrue(control.receive().has("pong"))
                        }
                    }
                }
            }
        }
    }
}
