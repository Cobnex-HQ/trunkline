package trunkline

import android.media.*
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import android.view.Surface
import java.nio.ByteBuffer

// Each codec or track is created, used and released on its own worker.
class Playback(private val surface: Surface, private val audioEnabled:Boolean, private val refresh:()->Unit,
               private val geometry:(Int,Int)->Unit, private val problem:(String)->Unit) {
    private val callbacks=HandlerThread("Trunkline codec output").apply { start() }
    private val handler=Handler(callbacks.looper)
    private var inputs=LinkedBlockingQueue<Int>()
    private var opus:OpusPlayback?=null
    @Volatile private var codec: MediaCodec? = null
    private var speaker: AudioTrack? = null
    private var sps:ByteArray?=null
    private var pps:ByteArray?=null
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
    @Volatile var videoCodec="Waiting"
        private set
    @Volatile var audioCodec="Off"
        private set
    @Volatile var audioFramesWritten = 0L
        private set
    @Volatile var audioUnderruns = 0
        private set
    @Volatile var decodeMs=0L
        private set
    private var lastRefresh=0L
    val recoveries get() = pipeline.recoveries
    private fun retry() {
        val now=System.nanoTime()
        if(lastRefresh==0L || now-lastRefresh>=500_000_000L) {
            lastRefresh=now
            refresh()
        }
    }
    private val pipeline: MediaPipeline = MediaPipeline(
        video={ pic -> withVideo { decode(pic) } }, audio=::play, refresh=refresh,
        releaseVideo={
            val old=codec
            codec=null
            runCatching { old?.release() }
            callbacks.quitSafely()
        },
        releaseAudio={ runCatching { opus?.close() }; runCatching { speaker?.release() } }
    )

    fun accept(frame:Media) {
        if(!closed && (audioEnabled || frame !is Sound)) pipeline.offer(frame)
    }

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
            if (speaker == null) runCatching {
                android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_AUDIO)
            }
            val audio=speaker ?: AudioTrack.Builder().setAudioAttributes(AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA).build()).setAudioFormat(AudioFormat.Builder()
                .setSampleRate(48000).setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
                .setBufferSizeInBytes(maxOf(16384,AudioTrack.getMinBufferSize(48000,12,2)))
                .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY).build().also { speaker=it; it.play() }
            if (frame.opus) {
                val decoder = opus ?: OpusPlayback { pcm ->
                    while (!closed && pcm.hasRemaining()) {
                        // AudioTrack advances the ByteBuffer position on every successful write.
                        val written = audio.write(pcm, pcm.remaining(), AudioTrack.WRITE_BLOCKING)
                        check(written > 0)
                        audioFramesWritten += written / 4
                    }
                }.also { opus = it }
                decoder.play(frame.data)
                audioCodec = "Opus"
            } else {
                var offset = 0
                while (!closed && offset < frame.data.size) {
                    val written = audio.write(frame.data, offset, frame.data.size - offset, AudioTrack.WRITE_BLOCKING)
                    check(written > 0)
                    offset += written
                    audioFramesWritten += written / 4
                }
                audioCodec = "PCM"
            }
            val count = audio.underrunCount
            if (count > audioUnderruns) pipeline.audioUnderrun()
            audioUnderruns = count
        } catch (_:Exception) {
            muted=true
            if(!closed) problem("Audio unavailable")
        }
    }
    private fun decode(pic:Picture) {
        if(!pic.sps.contentEquals(sps) || !pic.pps.contentEquals(pps)) {
            if(!pic.key) { retry(); return }
            val old=codec
            codec=null
            old?.release()
            val mime=if(pic.hevc) "video/hevc" else "video/avc"
            val format=MediaFormat.createVideoFormat(mime,pic.width,pic.height)
            format.setByteBuffer("csd-0",ByteBuffer.wrap(pic.sps))
            if(!pic.hevc) format.setByteBuffer("csd-1",ByteBuffer.wrap(pic.pps))
            format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE,LIMIT)
            val decoder=MediaCodec.createDecoderByType(mime)
            codec=decoder
            if(Build.VERSION.SDK_INT>=30 && decoder.codecInfo.getCapabilitiesForType(mime)
                .isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency))
                format.setInteger(MediaFormat.KEY_LOW_LATENCY,1)
            // Callbacks own output indices. Old configurations cannot feed the next input queue.
            val available=LinkedBlockingQueue<Int>()
            inputs=available
            decoder.setCallback(object:MediaCodec.Callback() {
                override fun onInputBufferAvailable(c:MediaCodec,index:Int) {
                    if(c===codec && !closed) available.offer(index)
                }
                override fun onOutputFormatChanged(c:MediaCodec,format:MediaFormat) {}
                override fun onError(c:MediaCodec,error:MediaCodec.CodecException) {
                    if(c===codec && !closed) {
                        close()
                        problem("Video decoder unavailable. Switch to Preview.")
                    }
                }
                private var pending = -1
                private val present=Runnable {
                    if(decoder===codec && !closed && pending>=0) withVideo {
                        decoder.releaseOutputBuffer(pending,System.nanoTime())
                        pending = -1
                        shown=true
                    }
                }
                override fun onOutputBufferAvailable(c:MediaCodec,index:Int,info:MediaCodec.BufferInfo) {
                    if(c!==codec || closed) return
                    withVideo {
                        decodeMs=maxOf(0,(System.nanoTime()/1000-info.presentationTimeUs)/1000)
                        // Discard obsolete decoded output only. Compressed references stay intact.
                        if(pending>=0) c.releaseOutputBuffer(pending,false) else handler.post(present)
                        pending=index
                    }
                }
            },handler)
            decoder.setOnFrameRenderedListener({ c,_,now ->
                if(c===codec && !closed && now>lastFrame) {
                    lastFrame=now
                    frames++
                    if(now-since>=1_000_000_000L) {
                        rate=(frames*1_000_000_000L/(now-since)).toInt()
                        frames=0
                        since=now
                    }
                }
            },handler)
            decoder.configure(format,surface,null,0)
            decoder.start()
            videoCodec=if(pic.hevc) "HEVC" else "H.264"
            sps=pic.sps
            pps=pic.pps
            geometry(pic.width,pic.height)
        }
        val decoder=codec ?: return
        if(needsKey && !pic.key) { retry(); return }
        val index=inputs.poll(32,TimeUnit.MILLISECONDS) ?: -1
        if(index>=0) {
            decoder.getInputBuffer(index)!!.apply { clear(); put(pic.data) }
            pts=maxOf(pts+1,System.nanoTime()/1000)
            decoder.queueInputBuffer(index,0,pic.data.size,pts,if(pic.key) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0)
            needsKey=false
        } else { needsKey=true; retry() }
    }
    fun close() {
        closed=true
        pipeline.close()
    }
}
