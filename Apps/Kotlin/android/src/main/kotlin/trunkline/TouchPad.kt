package trunkline

import android.view.*
import android.content.Context
import android.graphics.*
import kotlin.math.*

class TouchPad(context:Context, private val move:(Double,Double,String)->Unit,
               private val wheel:(Double,Double)->Unit): View(context) {
    constructor(context:Context) : this(context,{_,_,_->},{_,_->})
    var relative=false
    var available:()->Boolean={false}
    private var xPos=.5
    private var yPos=.5
    private val marker=Paint(Paint.ANTI_ALIAS_FLAG).apply { style=Paint.Style.STROKE }
    private var lastMotion=0L
    override fun onDraw(canvas:Canvas) {
        super.onDraw(canvas)
        if(!relative || !available()) return
        val age=android.os.SystemClock.uptimeMillis()-lastMotion
        if(age>=350) return
        val d=resources.displayMetrics.density
        marker.strokeWidth=3*d
        marker.color=Color.BLACK
        canvas.drawCircle(xPos.toFloat()*width,yPos.toFloat()*height,6*d,marker)
        marker.strokeWidth=1.5f*d
        marker.color=Color.WHITE
        canvas.drawCircle(xPos.toFloat()*width,yPos.toFloat()*height,6*d,marker)
        postInvalidateDelayed(350-age)
    }
    private var downX=0f
    private var downY=0f
    private var prevX=0f
    private var prevY=0f
    private var held=false
    private var scrolling=false
    private var moved=false
    private val slop=ViewConfiguration.get(context).scaledTouchSlop
    private val hold=Runnable { if(!scrolling && !moved && !held && available()) {
        move(xPos,yPos,"rightClick"); moved=true
    } }
    init { contentDescription="Shared desktop"; isClickable=true }
    override fun performClick():Boolean {
        super.performClick()
        if(available()) { move(xPos,yPos,"down"); move(xPos,yPos,"up") }
        return true
    }
    override fun onGenericMotionEvent(event:MotionEvent):Boolean {
        if(event.actionMasked==MotionEvent.ACTION_SCROLL && available()) {
            wheel(event.getAxisValue(MotionEvent.AXIS_HSCROLL)*60.0,event.getAxisValue(MotionEvent.AXIS_VSCROLL)*60.0)
            return true
        }
        return super.onGenericMotionEvent(event)
    }
    override fun onHoverEvent(event:MotionEvent):Boolean {
        if(available() && width>0 && height>0) {
            xPos=(event.x/width).toDouble().coerceIn(0.0,1.0)
            yPos=(event.y/height).toDouble().coerceIn(0.0,1.0)
            move(xPos,yPos,"move")
        }
        return true
    }
    fun release() {
        removeCallbacks(hold)
        if(held) move(xPos,yPos,"up")
        held=false
    }
    override fun onDetachedFromWindow() { release(); super.onDetachedFromWindow() }
    override fun onTouchEvent(e:MotionEvent):Boolean {
        if(!available() || width<1 || height<1) return false
        val track=relative && !e.isFromSource(InputDevice.SOURCE_MOUSE)
        val dx=e.x-prevX; val dy=e.y-prevY
        prevX=e.x; prevY=e.y
        if(!track && !scrolling && e.pointerCount==1) {
            xPos=(e.x/width).toDouble().coerceIn(0.0,1.0)
            yPos=(e.y/height).toDouble().coerceIn(0.0,1.0)
        }
        when(e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                scrolling=false; moved=false; downX=e.x; downY=e.y
                if(!track) { xPos=(e.x/width).toDouble(); yPos=(e.y/height).toDouble() }
                if(e.buttonState and MotionEvent.BUTTON_SECONDARY != 0) {
                    move(xPos,yPos,"rightClick"); moved=true
                } else postDelayed(hold,500)
            }
            MotionEvent.ACTION_POINTER_DOWN -> { release(); scrolling=true }
            MotionEvent.ACTION_MOVE -> {
                if(scrolling) { if(e.pointerCount>1) wheel(dx.toDouble(),dy.toDouble()); return true }
                if(!moved && hypot(e.x-downX,e.y-downY)>slop) {
                    removeCallbacks(hold); moved=true
                    if(!track) { held=true; move((downX/width).toDouble(),(downY/height).toDouble(),"down") }
                }
                if(moved) {
                    if(track) {
                        lastMotion=android.os.SystemClock.uptimeMillis()
                        postInvalidateOnAnimation()
                        xPos=(xPos+dx/width*1.4).coerceIn(0.0,1.0)
                        yPos=(yPos+dy/height*1.4).coerceIn(0.0,1.0)
                    }
                    move(xPos,yPos,"move")
                }
            }
            MotionEvent.ACTION_UP -> { release(); if(!scrolling && !moved) performClick() }
            MotionEvent.ACTION_CANCEL -> release()
        }
        return true
    }
}

fun keyForMac(event:KeyEvent):Pair<Int,Int>? {
    val code=event.keyCode
    val key=when(code) {
        in KeyEvent.KEYCODE_A..KeyEvent.KEYCODE_Z -> intArrayOf(0,11,8,2,14,3,5,4,34,38,40,37,46,45,31,35,12,15,1,17,32,9,13,7,16,6)[code-KeyEvent.KEYCODE_A]
        in 7..16 -> intArrayOf(29,18,19,20,21,23,22,26,28,25)[code-7]
        in 131..142 -> intArrayOf(122,120,99,118,96,97,98,100,101,109,103,111)[code-131]
        else -> mapOf(66 to 36,67 to 51,61 to 48,62 to 49,111 to 53,112 to 117,19 to 126,20 to 125,21 to 123,22 to 124,92 to 116,93 to 121,122 to 115,123 to 119,55 to 43,56 to 47,68 to 50,69 to 27,70 to 24,71 to 33,72 to 30,73 to 42,74 to 41,75 to 39,76 to 44)[code] ?: return null
    }
    val mods=(if(event.isShiftPressed) 0x20000 else 0) or (if(event.isCtrlPressed) 0x40000 else 0) or
        (if(event.isAltPressed) 0x80000 else 0) or (if(event.isMetaPressed) 0x100000 else 0)
    return key to mods
}
