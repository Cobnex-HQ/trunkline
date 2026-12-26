package trunkline

import android.media.MediaCodec
import android.media.MediaFormat
import java.nio.ByteBuffer
import java.nio.ByteOrder

/** The audio worker owns both the decoder and the blocking PCM sink. */
class OpusPlayback(private val output: (ByteBuffer) -> Unit) : AutoCloseable {
    private val decoder = MediaCodec.createDecoderByType("audio/opus")
    private val info = MediaCodec.BufferInfo()
    private var pts = 0L

    init {
        try {
            val head = ByteBuffer.allocate(19).order(ByteOrder.LITTLE_ENDIAN)
            head.put("OpusHead".toByteArray()).put(1).put(2).putShort(0).putInt(48000).putShort(0).put(0)
            head.rewind()
            val format = MediaFormat.createAudioFormat("audio/opus",48000,2)
            format.setByteBuffer("csd-0",head)
            format.setByteBuffer("csd-1",ByteBuffer.allocate(8))
            format.setByteBuffer("csd-2",ByteBuffer.allocate(8))
            decoder.configure(format,null,null,0)
            decoder.start()
        } catch (e:Exception) {
            decoder.release()
            throw e
        }
    }

    fun play(packet: ByteArray) {
        val index=decoder.dequeueInputBuffer(10000)
        if(index>=0) {
            decoder.getInputBuffer(index)!!.apply { clear(); put(packet) }
            decoder.queueInputBuffer(index,0,packet.size,pts,0)
            pts+=20000
        }
        var wait=10000L
        while(true) {
            val i=decoder.dequeueOutputBuffer(info,wait)
            if(i==MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) continue
            if(i<0) return
            // Both decoder and sink live on the audio worker. Keep the codec
            // buffer valid until the sink has consumed all its PCM, even on short writes.
            try {
                if (info.size > 0) output(checkNotNull(decoder.getOutputBuffer(i)))
            } finally { decoder.releaseOutputBuffer(i, false) }
            wait=0L
        }
    }
    override fun close() = decoder.release()
}
