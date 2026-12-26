package trunkline

import java.nio.ByteBuffer
import java.util.UUID
import kotlin.math.*

fun retrySeconds(attempt:Int) = if(attempt in 0..4) 1 shl attempt else null
fun control(action:String, value:Any) = message("control", "_0" to mapOf(
    "id" to UUID.randomUUID().toString(), "action" to message(action,"_0" to value)))

fun desktopSize(width:Int,height:Int): Pair<Int,Int> {
    require(width>0 && height>0)
    val ratio = (max(width,height).toDouble()/min(width,height)).coerceAtMost(2.0)
    val short = min(width,height).coerceIn(1024,min(3072/ratio,sqrt(6000000/ratio)).toInt()) and -2
    val long = (short*ratio).toInt() and -2
    return if(width>height) long to short else short to long
}

data class ConsoleBytes(val id:UUID,val reset:Boolean,val data:ByteArray): Media
data class Picture(val width:Int,val height:Int,val sps:ByteArray,val pps:ByteArray,val key:Boolean,val data:ByteArray,val hevc:Boolean=false): Media
data class Sound(val data:ByteArray,val opus:Boolean=false): Media
sealed interface Media {
    companion object {
        fun parse(bytes:ByteArray): Media {
            require(bytes.size in 3..LIMIT)
            val b = ByteBuffer.wrap(bytes)
            fun number() = b.short.toInt() and 65535
            fun chunk(n:Int) = ByteArray(n).also { b.get(it) }
            return when(val type=b.get().toInt()) {
                3 -> {
                    require(bytes.size in 38..524326)
                    val id = UUID.fromString(chunk(36).decodeToString())
                    val reset = b.get().toInt().also { require(it in 0..1) }
                    ConsoleBytes(id,reset==1,chunk(b.remaining()))
                }
                4 -> {
                    require(number()==960 && b.remaining() in 1..1275)
                    Sound(chunk(b.remaining()),opus=true)
                }
                2 -> {
                    val frames = number()
                    require(frames in 1..4096 && b.remaining()==frames*4)
                    Sound(chunk(b.remaining()))
                }
                1,5 -> {
                    val hevc=type==5
                    val w=number(); val h=number(); val ns=number(); val np=number()
                    require(w in 1..4096 && h in 1..4096 && ns in 1..4096 && np in 1..4096)
                    val prefix=byteArrayOf(0,0,0,1)
                    val vps=if(hevc) {
                        val nv=number()
                        require(nv in 1..4096)
                        prefix+chunk(nv)
                    } else null
                    val sps=prefix+chunk(ns); val pps=prefix+chunk(np)
                    require(b.hasRemaining())
                    val start=b.position()
                    var key=false
                    while(b.hasRemaining()) {
                        val n=b.int
                        require(n in 1..b.remaining())
                        b.putInt(b.position()-4,1)
                        val first=b.get(b.position()).toInt()
                        if(hevc) {
                            require(n>=2)
                            if((first ushr 1 and 63) in 16..21) key=true
                        } else if(first and 31 == 5) key=true
                        b.position(b.position()+n)
                    }
                    if(vps!=null) Picture(w,h,vps+sps+pps,byteArrayOf(),key,bytes.copyOfRange(start,bytes.size),true)
                    else Picture(w,h,sps,pps,key,bytes.copyOfRange(start,bytes.size))
                }
                else -> error("Unknown media type")
            }
        }
    }
}
