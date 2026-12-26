package trunkline

import java.io.*
import java.util.UUID
import kotlin.test.*

class WorkspaceTest {
    @Test fun hevcParameterSetsMatchSwiftFraming() {
        val bytes=byteArrayOf(5,5,0,2,-48,0,1,0,1,0,1,64,66,68,0,0,0,2,38,1)
        val packet=Media.parse(bytes.copyOf()) as Picture
        assertTrue(packet.hevc && packet.key)
        assertContentEquals(byteArrayOf(0,0,0,1,64,0,0,0,1,66,0,0,0,1,68),packet.sps)
        assertContentEquals(byteArrayOf(0,0,0,1,38,1),packet.data)
        assertFails { Media.parse(bytes.copyOf(10)) }
        assertFails { Media.parse(bytes.copyOf().apply { this[10]=0 }) }
    }

    @Test fun opusPacketsRequireTwentyMillisecondFrames() {
        val sound = Media.parse(byteArrayOf(4,3,-64,1,2)) as Sound
        assertTrue(sound.opus)
        assertContentEquals(byteArrayOf(1,2),sound.data)
        assertFails { Media.parse(byteArrayOf(4,0,1,1)) }
        assertFails { Media.parse(byteArrayOf(4,3,-64)) }
        assertFails { Media.parse(byteArrayOf(4,3,-64)+ByteArray(1276)) }
    }
    @Test fun terminalBinaryPreservesIdAndReset() {
        val id = UUID.randomUUID()
        val packet = Media.parse(byteArrayOf(3)+id.toString().uppercase().toByteArray()+byteArrayOf(1,65)) as ConsoleBytes
        assertEquals(id,packet.id)
        assertTrue(packet.reset)
        assertEquals("A",packet.data.decodeToString())
    }
    @Test fun nativeVideoConvertsBigEndianNalLengths() {
        val packet = Media.parse(byteArrayOf(1,5,0,2,-48,0,1,0,1,103,104,0,0,0,2,101,11)) as Picture
        assertTrue(packet.key)
        assertEquals(1280,packet.width)
        assertEquals(720,packet.height)
        assertContentEquals(byteArrayOf(0,0,0,1,101,11),packet.data)
    }
    @Test fun rejectTruncatedMedia() {
        for (bytes in listOf(byteArrayOf(2,0,1,0),byteArrayOf(3,0), byteArrayOf(1,5,0,2,-48,0,1,0,1,103,104,0,0,0,8,101)))
            assertFails { Media.parse(bytes) }
        assertEquals(4,(Media.parse(byteArrayOf(2,0,1,0,0,0,0)) as Sound).data.size)
    }
    @Test fun swiftControlShape() {
        val action = control("system","missionControl").getAsJsonObject("control").getAsJsonObject("_0")
        UUID.fromString(action["id"].asString)
        assertEquals("missionControl",action.getAsJsonObject("action").getAsJsonObject("system")["_0"].asString)
    }
    @Test fun tabletFitsHostBounds() {
        for ((w,h) in listOf(2560 to 1800, 720 to 1680, 3840 to 2160, 1800 to 2560)) {
            val (a,b) = desktopSize(w,h)
            assertTrue(a*b<=6000000 && minOf(a,b)>=1024 && maxOf(a,b)<=3072 && maxOf(a,b)<=2*minOf(a,b))
            assertTrue(a%2==0 && b%2==0)
        }
        assertEquals(2560 to 1800,desktopSize(2560,1800))
    }
    @Test fun retriesBounded() {
        assertEquals(listOf(1,2,4,8,16,null),(0..5).map(::retrySeconds))
    }
}
