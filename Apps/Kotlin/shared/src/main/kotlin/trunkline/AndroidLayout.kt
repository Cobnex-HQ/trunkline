package trunkline

/** Android window dimensions in dp, including resized and multi-window activities. */
data class AndroidLayout(val width:Int,val height:Int) {
    val short get() = height < 480
    val rail get() = width >= 600
    val split get() = width >= 840 && !short
}
