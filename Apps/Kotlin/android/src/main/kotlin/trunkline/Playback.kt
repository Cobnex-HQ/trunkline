package trunkline

import android.media.*
import android.os.Build
import android.view.Surface
import java.nio.ByteBuffer

// Each codec or track is created, used and released on its own worker.
class Playback(private val surface: Surface, private val refresh:()->Unit,
               private val geometry:(Int,Int)->Unit, private val problem:(String)->Unit) {
    private var codec: MediaCodec? = null
    private var speaker: AudioTrack? = null
    private var header: ByteArray? = null
    @Volatile private var closed=false
    private var needsKey=true
    private var muted=false
    private var pts=0L
    private var frames=0
    private var since=System.nanoTime()
    @Volatile private var rate=0
    @Volatile private var lastFrame=0L
    val fps get() = if(System.nanoTime()-lastFrame > 1_500_000_000L) 0 else rate
    @Volatile var shown=false
    private val info=MediaCodec.BufferInfo()
    private val pipeline=MediaPipeline(
        video={ pic -> withVideo { decode(pic) } }, audio=::play, refresh=refresh,
        drain={ withVideo { codec?.let { drain(it) } } },
        releaseVideo={ runCatching { codec?.release() } },
        releaseAudio={ runCatching { speaker?.release() } }
    )

    fun accept(frame:Media) { if(!closed) pipeline.offer(frame) }

    private inline fun withVideo(work:()->Unit) {
        if(closed || !surface.isValid) return
        try { work() } catch (_:Exception) {
            if(!closed) {
                close()
                problem("Video decoder unavailable. Switch to Preview.")
            }
        }
    }

    private fun play(frame:Sound) {
        if(muted || closed) return
        try {
            val audio=speaker ?: AudioTrack.Builder().setAudioAttributes(AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA).build()).setAudioFormat(AudioFormat.Builder()
                .setSampleRate(48000).setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
                .setBufferSizeInBytes(maxOf(16384,AudioTrack.getMinBufferSize(48000,12,2)))
                .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY).build().also { speaker=it; it.play() }
            var offset=0
            while(!closed && offset<frame.data.size) {
                val written=audio.write(frame.data,offset,frame.data.size-offset,AudioTrack.WRITE_BLOCKING)
                check(written>0)
                offset+=written
            }
        } catch (_:Exception) {
            muted=true
            if(!closed) problem("Audio unavailable")
        }
    }
    private fun decode(pic:Picture) {
        val formatKey=pic.sps+pic.pps
        if(!formatKey.contentEquals(header)) {
            if(!pic.key) { refresh(); return }
            codec?.release()
            val format=MediaFormat.createVideoFormat("video/avc",pic.width,pic.height)
            format.setByteBuffer("csd-0",ByteBuffer.wrap(pic.sps))
            format.setByteBuffer("csd-1",ByteBuffer.wrap(pic.pps))
            format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE,LIMIT)
            val decoder=MediaCodec.createDecoderByType("video/avc")
            codec=decoder
            if(Build.VERSION.SDK_INT>=30 && decoder.codecInfo.getCapabilitiesForType("video/avc")
                .isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency))
                format.setInteger(MediaFormat.KEY_LOW_LATENCY,1)
            decoder.configure(format,surface,null,0)
            decoder.start()
            header=formatKey
            geometry(pic.width,pic.height)
        }
        val decoder=codec ?: return
        if(needsKey && !pic.key) return
        drain(decoder)
        val index=decoder.dequeueInputBuffer(16000)
        if(index>=0) {
            decoder.getInputBuffer(index)!!.apply { clear(); put(pic.data) }
            pts=maxOf(pts+1,System.nanoTime()/1000)
            decoder.queueInputBuffer(index,0,pic.data.size,pts,if(pic.key) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0)
            needsKey=false
        } else { needsKey=true; refresh() }
        drain(decoder)
    }
    private fun drain(decoder:MediaCodec) {
        while(!closed) {
            val index=decoder.dequeueOutputBuffer(info,0)
            if(index==MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) continue
            if(index<0) break
            decoder.releaseOutputBuffer(index,true)
            shown=true
            frames++
            val now=System.nanoTime()
            lastFrame=now
            if(now-since>=1000000000) {
                rate=(frames*1000000000L/(now-since)).toInt()
                frames=0; since=now
            }
        }
    }
    fun close() {
        closed=true
        pipeline.close()
    }
}
