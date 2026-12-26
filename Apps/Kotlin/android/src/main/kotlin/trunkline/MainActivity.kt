package trunkline

import android.content.*
import android.content.res.*
import android.graphics.*
import android.graphics.drawable.GradientDrawable
import android.os.*
import android.provider.OpenableColumns
import android.text.InputType
import android.view.*
import android.view.inputmethod.InputMethodManager
import android.widget.*
import androidx.activity.OnBackPressedCallback
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import androidx.core.view.*
import com.google.android.material.color.DynamicColors
import com.google.android.material.color.MaterialColors
import com.google.android.material.bottomnavigation.BottomNavigationView
import com.google.android.material.navigationrail.NavigationRailView
import com.google.android.material.navigation.NavigationBarView
import com.google.android.material.materialswitch.MaterialSwitch
import com.google.android.material.textfield.TextInputEditText
import com.google.android.material.textfield.TextInputLayout
import com.google.android.material.appbar.MaterialToolbar
import com.google.android.material.slider.Slider
import com.google.android.material.R as Material
import com.trunkline.android.R
import androidx.core.content.edit

import com.google.android.material.button.MaterialButton
import com.google.android.material.dialog.MaterialAlertDialogBuilder
import com.google.gson.JsonObject
import java.util.*

class MainActivity : AppCompatActivity(), Viewer {
    private val prefs by lazy { getSharedPreferences("preferences",MODE_PRIVATE) }
    private val saved by lazy { SavedHosts(this) }
    private val handler=Handler(Looper.getMainLooper())
    private val layout get() = AndroidLayout(resources.configuration.screenWidthDp,resources.configuration.screenHeightDp)
    private val wide get() = layout.rail
    private lateinit var skin: Context
    private fun applyPalette() {
        val base=ContextThemeWrapper(this,if(dark) R.style.TrunklineDark else R.style.TrunklineLight)
        skin=if(prefs.getInt("theme",0)==0) DynamicColors.wrapContextIfAvailable(base) else base
    }
    private val dark get()=when(prefs.getInt("theme",0)) {
        1->false; 2->true; else->resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK == Configuration.UI_MODE_NIGHT_YES
    }
    private fun role(attr:Int)=MaterialColors.getColor(skin,attr,"Trunkline")
    private val paper get()=role(Material.attr.colorSurface)
    private val card get()=role(Material.attr.colorSurfaceContainerLow)
    private val ink get()=role(Material.attr.colorOnSurface)
    private val dim get()=role(Material.attr.colorOnSurfaceVariant)
    private val blue get()=role(androidx.appcompat.R.attr.colorPrimary)
    private val tint get()=role(Material.attr.colorSecondaryContainer)
    private val accent get()=role(androidx.appcompat.R.attr.colorPrimary)
    private val onAccent get()=role(Material.attr.colorOnPrimary)
    private fun dp(i:Int)=(i*resources.displayMetrics.density).toInt()
    private fun box(fill:Int,radius:Int=20)=GradientDrawable().apply { cornerRadius=dp(radius).toFloat(); setColor(fill) }
    private fun row()=LinearLayout(this).apply { gravity=Gravity.CENTER_VERTICAL }
    private fun col(inset:Int=0)=LinearLayout(this).apply { orientation=LinearLayout.VERTICAL; setPadding(dp(inset)) }
    private fun LinearLayout.flex(v:View) = addView(v,if(orientation==LinearLayout.VERTICAL)
        LinearLayout.LayoutParams(-1,0,1f) else LinearLayout.LayoutParams(0,-2,1f))
    private fun LinearLayout.space(i:Int=12) = addView(Space(this@MainActivity),dp(i),dp(i))
    private fun scroll(v:View)=ScrollView(this).apply { addView(v,FrameLayout.LayoutParams(-1,-2)); isFillViewport=true }
    private fun label(value:String,size:Int=16,fg:Int=ink,strong:Boolean=false)=TextView(skin).apply {
        text=value; textSize=size.toFloat(); setTextColor(fg); setPadding(0,dp(4),0,dp(4))
        if(strong) typeface=Typeface.create("sans-serif-medium",Typeface.NORMAL)
    }
    private fun field(title:String,secret:Boolean=false)=TextInputEditText(skin).apply {
        hint=title; isSingleLine=true; isSaveEnabled=false
        inputType=InputType.TYPE_CLASS_TEXT or if(secret) InputType.TYPE_TEXT_VARIATION_PASSWORD else InputType.TYPE_TEXT_VARIATION_URI
        setTextColor(ink); setHintTextColor(dim); textSize=16f
        background=box(paper,12).apply { setStroke(dp(1),role(Material.attr.colorOutlineVariant)) }
        minHeight=dp(54); setPadding(dp(16),dp(12),dp(12),dp(12))
    }
    private fun button(title:String,primary:Boolean=false,action:()->Unit)=MaterialButton(skin).apply {
        text=title; isAllCaps=false; minWidth=0; minimumWidth=0; minHeight=dp(48)
        setPadding(dp(16),dp(8),dp(16),dp(8))
        setTextColor(if(primary) onAccent else role(Material.attr.colorOnSecondaryContainer))
        backgroundTintList=ColorStateList.valueOf(if(primary) accent else tint)
        setOnClickListener { action() }
    }
    private fun icon(id:Int,title:String,action:()->Unit)=MaterialButton(skin,null,Material.attr.materialIconButtonStyle).apply {
        contentDescription=title; tooltipText=title
        setIconResource(id); iconSize=dp(24)
        iconTint=ColorStateList.valueOf(dim)
        minimumWidth=dp(48); minWidth=dp(48); minHeight=dp(48)
        setPadding(dp(12)); iconPadding=0
        setOnClickListener { action() }
    }
    private fun glyph(id:Int,fg:Int=blue)=ImageView(skin).apply {
        setImageResource(id); imageTintList=ColorStateList.valueOf(fg)
    }
    private fun textAction(title:String,action:()->Unit)=MaterialButton(skin,null,androidx.appcompat.R.attr.borderlessButtonStyle).apply {
        text=title; isAllCaps=false; minHeight=dp(48); setOnClickListener { action() }
    }
    private fun dialog()=MaterialAlertDialogBuilder(skin)
    private fun options(title:String,items:List<String>,choose:(Int)->Unit) {
        dialog().setTitle(title).setItems(items.toTypedArray()) { _,i->choose(i) }.show()
    }
    private fun confirm(title:String,action:()->Unit) {
        dialog().setTitle(title).setPositiveButton("Continue"){_,_->action()}.setNegativeButton("Cancel",null).show()
    }
    private fun prompt(title:String,action:(String)->Unit) {
        val edit=field(title)
        dialog().setTitle(title).setView(col(16).apply { setBackgroundColor(card); addView(edit) })
            .setPositiveButton("Send") { _,_-> if(!edit.text.isNullOrEmpty()) action(edit.text.toString()) }.setNegativeButton("Cancel",null).show()
    }
    private fun page(v:View) {
        if(Build.VERSION.SDK_INT<35) {
            @Suppress("DEPRECATION")
            window.statusBarColor=if(fullscreen) Color.BLACK else paper
            @Suppress("DEPRECATION")
            window.navigationBarColor=if(fullscreen) Color.BLACK else card
        }
        val frame=FrameLayout(this).apply { setBackgroundColor(paper); addView(v,FrameLayout.LayoutParams(-1,-1)) }
        setContentView(frame)
        WindowCompat.setDecorFitsSystemWindows(window,false)
        WindowCompat.getInsetsController(window,frame).apply {
            isAppearanceLightStatusBars=!dark && !fullscreen
            isAppearanceLightNavigationBars=!dark && !fullscreen
            systemBarsBehavior=WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            if(fullscreen) hide(WindowInsetsCompat.Type.systemBars()) else show(WindowInsetsCompat.Type.systemBars())
        }
        ViewCompat.setOnApplyWindowInsetsListener(frame) { view,insets ->
            val safe=insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.ime() or WindowInsetsCompat.Type.displayCutout())
            view.setPadding(safe.left,safe.top,safe.right,safe.bottom)
            insets
        }
        frame.requestApplyInsets()
    }
    private lateinit var note:TextView
    private lateinit var link:EditText
    private lateinit var vpn:EditText
    private lateinit var pass:EditText
    private var client:Client?=null
    private var picking=false
    private var downloadPath:String?=null
    private var selectingClient:Client?=null
    private var host:Saved?=null
    private var connected=false
    private var foreground=true
    private var remember=false
    private var background=false
    private var attempt=0
    private var flags=emptySet<String>()
    private var tabs=listOf<String>()
    private var tab="Desktop"
    private var fullscreen=false
    private var click=false
    private var tablet=false
    private var native=false
    private var preferHEVC=false
    private val decoders by lazy {
        runCatching {
            android.media.MediaCodecList(android.media.MediaCodecList.REGULAR_CODECS)
                .codecInfos.filter { !it.isEncoder }.flatMap { it.supportedTypes.toList() }.toSet()
        }.getOrDefault(emptySet())
    }
    private var preferOpus=true
    private var highRefresh=false
    private var preferUDP=false
    private var audio=false
    private var profile="balanced"
    private var path=""
    private var latency=0L
    private val disconnectReceiver=object:BroadcastReceiver(){
        override fun onReceive(context:Context,intent:Intent) { disconnect("Disconnected") }
    }
    override fun onCreate(state:Bundle?) {
        super.onCreate(state)
        applyPalette()
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        ContextCompat.registerReceiver(this,disconnectReceiver,IntentFilter(packageName+".DISCONNECT"),ContextCompat.RECEIVER_NOT_EXPORTED)
        onBackPressedDispatcher.addCallback(this,object:OnBackPressedCallback(true) {
            override fun handleOnBackPressed() {
                when {
                    fullscreen -> { fullscreen=false; workspace() }
                    connected && tab=="Files" && path.isNotEmpty() -> client?.list(path.substringBeforeLast('/',""))
                    connected && tab=="Terminal" && activeTerminal!=null -> { activeTerminal=null; terminals() }
                    host!=null -> confirm("Disconnect from this computer?") { disconnect("Disconnected") }
                    else -> finish()
                }
            }
        })
        login()
    }
    override fun onConfigurationChanged(config:Configuration) {
        super.onConfigurationChanged(config)
        applyPalette()
        when {
            connected -> workspace()
            host==null -> login(link.text.toString(),vpn.text.toString(),pass.text.toString())
        }
    }
    private fun theme() {
        val choices=arrayOf("System and dynamic color","Light","Dark")
        dialog().setTitle("Appearance").setSingleChoiceItems(choices,prefs.getInt("theme",0)) { d,i ->
            d.dismiss()
            prefs.edit { putInt("theme",i) }
            applyPalette()
            if(connected) workspace() else login(link.text.toString(),vpn.text.toString(),pass.text.toString())
        }.setNegativeButton("Cancel",null).show()
    }
    private fun pairingInput(title:String,value:String,secret:Boolean=false,start:Int=0):Pair<TextInputLayout,TextInputEditText> {
        val layout=TextInputLayout(skin,null,Material.attr.textInputOutlinedStyle).apply {
            hint=title
            if(start!=0) setStartIconDrawable(start)
            endIconMode=if(secret) TextInputLayout.END_ICON_PASSWORD_TOGGLE else TextInputLayout.END_ICON_CLEAR_TEXT
        }
        val edit=TextInputEditText(layout.context).apply {
            isSingleLine=true; isSaveEnabled=false
            inputType=InputType.TYPE_CLASS_TEXT or if(secret) InputType.TYPE_TEXT_VARIATION_PASSWORD else InputType.TYPE_TEXT_VARIATION_URI
            setText(value)
        }
        layout.addView(edit,LinearLayout.LayoutParams(-1,-2))
        return layout to edit
    }
    private var vpnExpanded=false
    private fun login(address:String="",route:String="",code:String="",reason:String="") {
        val split=layout.split
        val hosts=saved.list()
        val body=if(split) row() else col()
        val brand=col()
        val form=col(if(split) 32 else 0)
        if(split) form.background=box(card,28)
        val top=MaterialToolbar(skin).apply {
            title="Trunkline"
            setTitleTextColor(ink)
            val logo=ImageView(skin).apply { setImageResource(R.mipmap.trunkline) }
            addView(logo,androidx.appcompat.widget.Toolbar.LayoutParams(dp(32),dp(32)).apply { gravity=Gravity.START or Gravity.CENTER_VERTICAL })
            title=null
            addView(label("Trunkline",22,ink,true).apply { setPadding(dp(12),0,0,0) })
            setBackgroundColor(paper)
            menu.add("Appearance").apply {
                setIcon(R.drawable.ic_palette)
                iconTintList=ColorStateList.valueOf(dim)
                setShowAsAction(android.view.MenuItem.SHOW_AS_ACTION_IF_ROOM)
                setOnMenuItemClickListener { theme(); true }
            }
            menu.add("Open Moonlight").setOnMenuItemClickListener {
                val launch=packageManager.getLaunchIntentForPackage("com.limelight")
                if(launch==null) warning("Optional Moonlight app is not installed.") else promptMoonlight(launch)
                true
            }
        }
        if(!layout.short && (hosts.isEmpty() || split)) {
            brand.addView(ImageView(skin).apply {
                setImageResource(R.drawable.linked_devices)
                scaleType=ImageView.ScaleType.FIT_CENTER
            },-1,dp(if(split) 184 else if(resources.configuration.screenHeightDp<730) 94 else 134))
            brand.space(if(split) 20 else 12)
        }
        if(hosts.isNotEmpty()) {
            brand.addView(label("Your computers",if(split) 30 else 24))
            hosts.forEach { item ->
                brand.space(8)
                val open:()->Unit={
                    if(item.password.isNotEmpty()) connect(item,true) else login(item.link,item.route)
                }
                brand.addView(row().apply {
                    setPadding(dp(16),dp(12),dp(4),dp(12)); background=box(card,20)
                    addView(glyph(R.drawable.desktop,role(Material.attr.colorOnSecondaryContainer)).apply {
                        background=box(tint,28); setPadding(dp(11))
                    },dp(46),dp(46))
                    space(16)
                    flex(col().apply {
                        addView(label(item.name,16,ink,true))
                        addView(label(if(item.route.isBlank()) "Local network" else "Private VPN",14,dim))
                    })
                    setOnClickListener { open() }
                    addView(textAction("Open",open))
                    addView(icon(R.drawable.ic_more,"Computer options") {
                        options(item.name,listOf("Edit connection","Forget computer")) {
                            if(it==0) login(item.link,item.route) else confirm("Forget this computer?") { saved.forget(item); login() }
                        }
                    })
                })
            }
            if(!split) brand.space(24)
        } else if(split) {
            brand.addView(label("Your desktop, anywhere",30).apply { gravity=Gravity.CENTER })
            brand.addView(label("Use the same Wi-Fi network or connect through your private VPN.",16,dim).apply {
                gravity=Gravity.CENTER; setPadding(dp(16),dp(8),dp(16),0)
            })
        }
        form.addView(label(if(hosts.isEmpty()) "Connect a computer" else "New connection",if(split) 28 else 26))
        form.addView(label("Enter the pairing details shown in Trunkline on your computer.",15,dim))
        val (pair,linkField)=pairingInput("Pairing link",address,start=R.drawable.ic_link)
        val (password,passField)=pairingInput("Connection passcode",code,true,R.drawable.ic_key)
        val (network,routeField)=pairingInput("Optional VPN IPv4",route)
        link=linkField; pass=passField; vpn=routeField
        form.space(18); form.addView(pair); form.space(12); form.addView(password)
        network.isVisible=vpnExpanded || route.isNotBlank()
        val toggle=textAction("Private VPN") { }.apply {
            iconGravity=MaterialButton.ICON_GRAVITY_TEXT_END
            setIconResource(if(network.isVisible) R.drawable.ic_up else R.drawable.ic_down)
            setOnClickListener {
                vpnExpanded=!network.isVisible
                network.isVisible=vpnExpanded
                setIconResource(if(vpnExpanded) R.drawable.ic_up else R.drawable.ic_down)
            }
        }
        form.addView(toggle,-2,-2)
        form.addView(network)
        fun setting(title:String,initial:Boolean,change:(Boolean)->Unit) {
            val control=MaterialSwitch(skin).apply {
                contentDescription=title
                isChecked=initial
                setOnCheckedChangeListener { _,checked-> change(checked) }
            }
            form.addView(row().apply {
                minimumHeight=dp(56)
                flex(label(title,16).apply { setPadding(0,dp(6),dp(6),dp(6)) })
                addView(control)
                setOnClickListener { control.toggle() }
            })
        }
        setting("Save passcode on this device",remember) { remember=it }
        setting("Stay connected in background",background) { background=it }
        note=label(reason,14,role(androidx.appcompat.R.attr.colorError)).apply { isVisible=reason.isNotEmpty() }
        form.addView(note)
        form.space(14)
        val submit=button("Connect",true) {
            pair.error=if(link.text.isBlank()) "Enter the pairing link" else null
            password.error=if(pass.text.isBlank()) "Enter the passcode" else null
            if(pair.error==null && password.error==null)
                connect(Saved("",link.text.toString().trim(),vpn.text.toString().trim(),pass.text.toString()),remember)
        }.apply {
            setIconResource(R.drawable.ic_forward)
            iconGravity=MaterialButton.ICON_GRAVITY_TEXT_END
            iconTint=ColorStateList.valueOf(onAccent)
        }
        form.addView(submit,-1,dp(60))
        pass.imeOptions=android.view.inputmethod.EditorInfo.IME_ACTION_DONE
        pass.setOnEditorActionListener { _,action,_ ->
            if(action==android.view.inputmethod.EditorInfo.IME_ACTION_DONE) submit.performClick() else false
        }
        if(split) { body.flex(brand); body.space(48); body.flex(form) }
        else { body.addView(brand); body.addView(form) }
        val outer=col().apply {
            gravity=Gravity.CENTER
            setPadding(dp(24),dp(12),dp(24),dp(24))
            addView(body,LinearLayout.LayoutParams(-1,-2).apply { gravity=Gravity.CENTER })
            body.addOnLayoutChangeListener { view,_,_,_,_,_,_,_,_ ->
                val target=minOf((measuredWidth-paddingLeft-paddingRight).coerceAtLeast(1),dp(if(split) 1060 else 480))
                if(view.layoutParams.width!=target) view.updateLayoutParams { width=target }
            }
        }
        page(col().apply { addView(top,-1,dp(64)); flex(scroll(outer)) })
    }
    private fun promptMoonlight(launch:Intent) {
        val computer=field("Paired computer name")
        dialog().setTitle("Moonlight desktop").setView(computer)
            .setNeutralButton("Open Moonlight"){_,_->startActivity(launch)}
            .setPositiveButton("Stream"){_,_->runCatching {
                startActivity(Intent().setClassName("com.limelight","com.limelight.ShortcutTrampoline")
                    .putExtra("Name",computer.text.toString().trim()).putExtra("AppName","Desktop"))
            }.onFailure { warning("Open Moonlight and select your computer.") }}.show()
    }
    private var pendingConnection: Pair<Saved,Boolean>?=null
    private val permission = registerForActivityResult(androidx.activity.result.contract.ActivityResultContracts.RequestPermission()) { granted->
        val pending=pendingConnection
        pendingConnection=null
        if(granted && pending!=null) connect(pending.first,pending.second)
        else warning("Allow local network access to reach your computer.")
    }
    private fun connect(item:Saved,save:Boolean) {
        if(Build.VERSION.SDK_INT>=37 && checkSelfPermission("android.permission.ACCESS_LOCAL_NETWORK")!=android.content.pm.PackageManager.PERMISSION_GRANTED) {
            pendingConnection=item to save
            permission.launch("android.permission.ACCESS_LOCAL_NETWORK")
            return
        }
        getSystemService(InputMethodManager::class.java).hideSoftInputFromWindow(window.decorView.windowToken,0)
        pass.text.clear()
        remember=save
        host=item
        attempt=0
        if(background) {
            if(Build.VERSION.SDK_INT>=33) requestPermissions(arrayOf(android.Manifest.permission.POST_NOTIFICATIONS),31)
            runCatching { startForegroundService(Intent(this,SessionService::class.java)) }.onFailure { background=false }
        }
        dial()
    }
    private fun waiting(text:String) {
        note=label(text,18,ink,true)
        page(col(24).apply {
            gravity=Gravity.CENTER
            addView(ProgressBar(this@MainActivity)); space(); addView(note); space()
            addView(button("Cancel") { disconnect("Connection cancelled") })
        })
    }
    private fun dial() {
        val item=host ?: return
        waiting(if(attempt==0) "Verifying computer…" else "Reconnecting · $attempt of 5")
        val session=Client(this) { runOnUiThread(it) }
        client=session
        session.start(item.link,item.password,"Trunkline Android",item.route) { pin->
            val ids=getSharedPreferences("identities",MODE_PRIVATE)
            val id=ids.getString(pin,null)?.let(UUID::fromString) ?: UUID.randomUUID()
            ids.edit(commit=true) { putString(pin,id.toString()) }
            check(ids.getString(pin,null)==id.toString())
            id
        }
    }
    override fun status(text:String,connected:Boolean) { disconnect(text) }
    override fun networkLost(text:String) {
        if(host?.name.isNullOrBlank()) return disconnect(text)
        clearSession()
        val delay=retrySeconds(attempt++) ?: return disconnect(text)
        waiting("Connection lost · Retrying in ${delay}s")
        handler.postDelayed({ dial() },delay*1000L)
    }
    private fun clearSession() {
        renderPending=false
        handler.removeCallbacksAndMessages(null)
        connected=false
        fullscreen=false
        stopMedia()
        client?.close()
        client=null
        latency=0
        pendingTablet=null
        creating=false
        activeTerminal=null
        history.clear()
        terminalRows=emptyList()
    }
    private fun disconnect(reason:String) {
        val item=host
        host=null
        clearSession()
        stopService(Intent(this,SessionService::class.java))
        path=""; tab="Desktop"; tablet=false; audio=false
        login(item?.link.orEmpty(),item?.route.orEmpty(),reason=reason)
    }
    override fun wantsMediaChannel()=true
    override fun capabilities(flags:Set<String>) { this.flags=flags }
    override fun ready(name:String,preview:Boolean,clicks:Boolean,files:Boolean) {
        val item=host?.copy(name=name.ifBlank { "Computer" }) ?: return
        val first=attempt==0
        host=item
        connected=true
        attempt=0
        click=clicks
        if(first) native="androidStreamV1" in flags
        native=native && "androidStreamV1" in flags
        audio=audio && "androidAudioV1" in flags
        tabs=buildList {
            if(preview || native) add("Desktop")
            if("portableOnly" !in flags) { add("Controls"); add("Terminal") }
            if(files) add("Files")
        }
        if(tabs.isEmpty()) return disconnect("This host has no enabled features.")
        if(tab !in tabs) tab=tabs.first()
        workspace()
        runCatching { saved.save(if(remember) item else item.copy(password="")) }.onFailure { warning("Could not save this computer.") }
    }
    override fun warning(text:String) { note.visibility=View.VISIBLE; note.text=text }
    override fun latency(ms:Long) { latency=ms; diagnostics() }
    override fun onStop() {
        foreground=false
        if(host!=null && !picking && !isChangingConfigurations) {
            if(background) stopMedia() else disconnect("Disconnected in background")
        }
        super.onStop()
    }
    override fun onStart() {
        super.onStart()
        val returning=!foreground
        foreground=true
        if(returning && connected && tab=="Desktop") workspace()
    }
    override fun onDestroy() {
        unregisterReceiver(disconnectReceiver)
        clearSession()
        stopService(Intent(this,SessionService::class.java))
        super.onDestroy()
    }
    private fun choose(item: Entry?) {
        if (item != null && !validLeaf(item.name)) return warning("Invalid file name")
        val action = if (item == null) Intent.ACTION_OPEN_DOCUMENT else Intent.ACTION_CREATE_DOCUMENT
        val intent = Intent(action).addCategory(Intent.CATEGORY_OPENABLE).setType("*/*")
        if (item != null) intent.setType("application/octet-stream").putExtra(Intent.EXTRA_TITLE,item.name)
        downloadPath = item?.path
        selectingClient = client
        picking = true
        try { startActivityForResult(intent, 23) } catch (_: Exception) {
            picking = false
            warning("No document picker available")
        }
    }

    @Deprecated("Platform document picker")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode,resultCode,data)
        if (requestCode != 23) return
        picking = false
        val session = selectingClient ?: return
        selectingClient = null
        if (resultCode != RESULT_OK || session !== client) return
        val uri = data?.data ?: return
        val path = downloadPath
        kotlin.concurrent.thread {
            try {
                if (path != null) {
                    session.download(path, requireNotNull(contentResolver.openOutputStream(uri,"w"))) { ok ->
                        if (!ok) runOnUiThread { warning("Incomplete download. Discard the partial file.") }
                    }
                } else {
                    val columns = arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
                    requireNotNull(contentResolver.query(uri,columns,null,null,null)).use {
                        require(it.moveToFirst() && !it.isNull(1))
                        session.upload(it.getString(0),it.getLong(1),requireNotNull(contentResolver.openInputStream(uri)))
                    }
                }
            } catch (_: Exception) { runOnUiThread { if (session === client) warning("Choose a readable file with a known size.") } }
        }
    }
    private lateinit var content:FrameLayout
    private lateinit var stats:TextView
    private var screen:FrameLayout?=null
    private var pad:TouchPad?=null
    private var image:ImageView?=null
    private var surface:SurfaceView?=null
    private var relative=false
    private var size:Pair<Int,Int>?=null
    @Volatile private var player:Playback?=null
    private val next=Runnable { if(image!=null && foreground) client?.preview() }
    private val tick=object:Runnable {
        override fun run() {
            diagnostics()
            if(screen!=null) handler.postDelayed(this,500)
        }
    }
    private fun diagnostics() {
        if(!connected || !::stats.isInitialized) return
        val route=if(host?.route.isNullOrEmpty()) "LAN" else "VPN"
        val rate=player?.fps?.takeIf { it>0 }?.let { "$it fps" }.orEmpty()
        val updated=listOfNotNull(route,latency.takeIf { it>0 }?.let { "$it ms" },rate.takeIf { it.isNotBlank() }).joinToString("  ·  ")
        if(stats.text!=updated) stats.text=updated
    }
    private fun workspace() {
        stopMedia()
        val body=col()
        content=FrameLayout(this)
        note=label("",14,dim).apply { setPadding(dp(16),dp(4),dp(16),dp(8)); visibility=View.GONE }
        stats=label("",13,dim)
        val bar=MaterialToolbar(skin).apply {
            setBackgroundColor(paper)
            setNavigationIcon(R.drawable.desktop)
            setNavigationIconTint(blue)
            navigationContentDescription="Connection details"
            setNavigationOnClickListener {
                dialog().setTitle(host?.name).setMessage(stats.text).setPositiveButton("Done",null).show()
            }
            addView(col().apply {
                addView(label(host?.name.orEmpty(),18,ink,true).apply { maxLines=1; setPadding(0); ellipsize=android.text.TextUtils.TruncateAt.END })
                addView(stats.apply { setPadding(0); maxLines=1 })
            })
            menu.add("Appearance").apply {
                setIcon(R.drawable.ic_palette); iconTintList=ColorStateList.valueOf(dim)
                setShowAsAction(android.view.MenuItem.SHOW_AS_ACTION_IF_ROOM)
                setOnMenuItemClickListener { theme(); true }
            }
            menu.add("Disconnect").apply {
                setIcon(R.drawable.ic_disconnect); iconTintList=ColorStateList.valueOf(role(androidx.appcompat.R.attr.colorError))
                setShowAsAction(android.view.MenuItem.SHOW_AS_ACTION_IF_ROOM)
                setOnMenuItemClickListener { disconnect("Disconnected"); true }
            }
        }
        val menu:NavigationBarView=if(wide) NavigationRailView(skin) else BottomNavigationView(skin)
        menu.labelVisibilityMode=if(layout.short && wide) NavigationBarView.LABEL_VISIBILITY_UNLABELED else NavigationBarView.LABEL_VISIBILITY_LABELED
        ViewCompat.setOnApplyWindowInsetsListener(menu) { _,insets->insets }
        tabs.forEachIndexed { index,title->
            val icon=when(title) {
                "Desktop" -> R.drawable.desktop
                "Files" -> R.drawable.files
                "Terminal" -> R.drawable.terminal
                else -> R.drawable.controls
            }
            menu.menu.add(0,index+1,index,title).setIcon(icon)
        }
        menu.selectedItemId=tabs.indexOf(tab)+1
        menu.setOnItemSelectedListener { item ->
            val destination=tabs[item.itemId-1]
            if(tab!=destination) { tab=destination; workspace() }
            true
        }
        if(!fullscreen) { body.addView(bar,-1,dp(64)); body.addView(note) }
        val middle=row()
        if(wide && !fullscreen) middle.addView(menu,-2,-1)
        middle.addView(content,LinearLayout.LayoutParams(0,-1,1f))
        body.flex(middle)
        if(!wide && !fullscreen) body.addView(menu)
        page(body)
        diagnostics()
        when(tab) {
            "Desktop" -> if(foreground) desktop()
            "Files" -> { warning("Loading shared folder…"); client?.list(path) }
            "Terminal" -> { terminals(); send("listTerminals"); activeTerminal?.let { attach(it) } }
            "Controls" -> { controls(null); send("requestControls") }
        }
    }
    private fun send(kind:String,vararg fields:Pair<String,Any>) { client?.request(message(kind,*fields)) }
    private fun strip(vararg actions:Pair<String,()->Unit>):HorizontalScrollView {
        val tools=row().apply { setPadding(dp(6),0,dp(6),0) }
        for((title,action) in actions) { tools.space(5); tools.addView(button(title,action=action)) }
        return HorizontalScrollView(this).apply { addView(tools); isHorizontalScrollBarEnabled=false }
    }
    private fun desktop() {
        val frame=FrameLayout(this).apply { setBackgroundColor(Color.BLACK) }
        screen=frame
        content.addView(frame,-1,-1)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        val input=native && "androidInputV1" in flags
        if(native) {
            val video=SurfaceView(this)
            surface=video
            video.holder.addCallback(object:SurfaceHolder.Callback {
                override fun surfaceCreated(holder:SurfaceHolder) {
                    if(video!==surface || !foreground) return
                    val session=client ?: return
                    val hevc=preferHEVC && "hevcV1" in flags && "video/hevc" in decoders
                    val opus=audio && preferOpus && "opus20V1" in flags && "audio/opus" in decoders
                    fun recover(reason:String) {
                        if(hevc || highRefresh) {
                            preferHEVC=false
                            highRefresh=false
                            workspace()
                            warning("Retrying with standard H.264 video.")
                        } else fallback(reason)
                    }
                    player=Playback(holder.surface,audio,{session.request(message("requestKeyframe"))},{w,h->
                        handler.post { if(video===surface) fit(w,h) }
                    },{msg->handler.post {
                        if(video===surface) {
                            if(msg.startsWith("Video")) recover(msg)
                            else if(opus) { preferOpus=false; workspace() }
                            else warning(msg)
                        }
                    }})
                    val power=getSystemService(PowerManager::class.java)
                    val constrained=power.isPowerSaveMode || (Build.VERSION.SDK_INT>=29 &&
                        power.currentThermalStatus>=PowerManager.THERMAL_STATUS_SEVERE)
                    val maximum=video.display?.supportedModes?.filter { mode ->
                        mode.physicalWidth==video.display.mode.physicalWidth &&
                            mode.physicalHeight==video.display.mode.physicalHeight
                    }?.maxOfOrNull { it.refreshRate } ?: 60f
                    val fps=when {
                        profile=="dataSaver" -> 30
                        !highRefresh || constrained || "fastFramesV1" !in flags -> 60
                        maximum>=119f -> 120
                        maximum>=89f -> 90
                        else -> 60
                    }
                    if(Build.VERSION.SDK_INT>=30) runCatching {
                        holder.surface.setFrameRate(fps.toFloat(),Surface.FRAME_RATE_COMPATIBILITY_DEFAULT)
                    }
                    session.openStream(message("openPortableStream","profile" to profile,"tablet" to tablet,"audio" to audio,
                        "fps" to fps,"opus" to opus,"hevc" to hevc), preferUDP && "udpMediaV1" in flags)
                    handler.postDelayed({
                        if(video===surface && player?.shown!=true) recover("No frames received. Showing preview.")
                    },8500)
                }
                override fun surfaceChanged(h:SurfaceHolder,f:Int,w:Int,height:Int) {}
                override fun surfaceDestroyed(holder:SurfaceHolder) { if(video===surface) endStream() }
            })
            frame.addView(video,-1,-1)
        } else {
            val still=ImageView(this).apply { scaleType=ImageView.ScaleType.FIT_CENTER }
            image=still
            frame.addView(still,-1,-1)
            client?.preview()
        }
        val touch=TouchPad(this,{x,y,phase->
            if(input) send("pointer","x" to x,"y" to y,"phase" to phase)
            else if(click && phase=="up") client?.click(x,y)
        },{x,y-> if(input) send("scroll","dx" to x.coerceIn(-1000.0,1000.0),"dy" to y.coerceIn(-1000.0,1000.0)) })
        touch.relative=relative && input
        touch.available={ if(native) input && player?.shown==true else click && image?.drawable!=null }
        pad=touch
        frame.addView(touch,-1,-1)
        frame.addOnLayoutChangeListener { _,_,_,_,_,_,_,_,_-> if(screen===frame) size?.let { fit(it.first,it.second) } }
        val actions=mutableListOf<Pair<String,()->Unit>>()
        actions.add((if(fullscreen) "Exit" else "Full screen") to { fullscreen=!fullscreen; workspace() })
        if("androidStreamV1" in flags) actions.add((if(native) "Preview" else "Stream") to {
            native=!native; tablet=false; workspace()
        })
        if(input) {
            actions.add("Keyboard" to { keyboard() })
            actions.add((if(relative) "Direct touch" else "Trackpad") to { relative=!relative; workspace() })
        }
        if(native && "androidAudioV1" in flags) actions.add((if(audio) "Mute" else "Sound on") to { audio=!audio; workspace() })
        if(native && "hevcV1" in flags && "video/hevc" in decoders) {
            actions.add((if(preferHEVC) "Use H.264" else "Prefer HEVC") to {
                preferHEVC=!preferHEVC
                workspace()
            })
        }
        if(native && "fastFramesV1" in flags && frame.display?.supportedModes?.any { it.refreshRate>=89f }==true) {
            actions.add((if(highRefresh) "Limit to 60 Hz" else "High refresh rate") to {
                highRefresh=!highRefresh
                workspace()
            })
        }
        if(native && "udpMediaV1" in flags) {
            actions.add((if(preferUDP) "Use TLS" else "Try encrypted UDP") to {
                preferUDP=!preferUDP
                workspace()
            })
        }
        if(native) actions.add("Stream statistics" to {
            val current=player
            val path=if(client?.udpActive==true) "Encrypted UDP" else if(client?.isolated==true) "Dedicated TLS" else "Shared TLS"
            val resolution=size?.let { "${it.first} × ${it.second}" } ?: "Waiting for video"
            val sound = if (audio && current != null)
                "\n${current.audioFramesWritten / 48000} s audio written · ${current.audioUnderruns} underruns"
            else ""
            dialog().setTitle("Stream statistics")
                .setMessage("$resolution\n$path\n${current?.videoCodec} · ${current?.audioCodec}\n${current?.fps ?: 0} rendered fps\n${current?.decodeMs ?: 0} ms last decode\n$latency ms round trip\n${current?.recoveries ?: 0} queue recoveries$sound")
                .setPositiveButton("Close",null).show()
        })
        if(native) actions.add("Quality" to {
            options("Stream quality",listOf("Save bandwidth · 30 fps","Responsive · 1280 px","Balanced · 1600 px","Sharper text · 1920 px","Local high · 20 Mbps")) {
                profile=listOf("dataSaver","responsive","balanced","detail","localHigh")[it]; workspace()
            }
        })
        if(native && wide) actions.add((if(tablet) "Main display" else "Extend display") to {
            if(tablet) { tablet=false; workspace() } else extend()
        })
        if(native) actions.add("Refresh frame" to { send("requestKeyframe") })
        val tools=row().apply {
            setPadding(dp(8),dp(4),dp(8),dp(4))
            background=box(role(Material.attr.colorSurfaceContainerHigh),36)
        }
        val overflow=mutableListOf<Pair<String,()->Unit>>()
        actions.forEach { action ->
            val (title,run)=action
            val drawable=when(title) {
                "Exit","Full screen" -> R.drawable.ic_expand
                "Keyboard" -> R.drawable.ic_keyboard
                "Mute","Sound on" -> R.drawable.ic_speaker
                "Refresh frame" -> if(layout.split) R.drawable.ic_refresh else 0
                else -> 0
            }
            if(drawable!=0) tools.addView(icon(drawable,title,run).apply {
                if(title=="Mute") { backgroundTintList=ColorStateList.valueOf(tint); iconTint=ColorStateList.valueOf(blue) }
            })
            else if(layout.split && (title=="Extend display" || title=="Main display" || title=="Quality" || title=="Trackpad" || title=="Direct touch"))
                tools.addView(textAction(title,run))
            else overflow.add(action)
        }
        if(overflow.isNotEmpty()) tools.addView(icon(R.drawable.ic_more,"More desktop tools") {
            options("Desktop tools",overflow.map { it.first }) { overflow[it].second() }
        })
        frame.addView(tools,FrameLayout.LayoutParams(-2,-2,Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL).apply { setMargins(dp(6),0,dp(6),dp(12)) })
        if(fullscreen) {
            tools.postDelayed({ tools.visibility=View.GONE },3500)
            frame.addView(icon(R.drawable.ic_more,"Desktop tools") { tools.isVisible=!tools.isVisible }.apply {
                background=box(card,24); alpha=.90f
            },FrameLayout.LayoutParams(dp(48),dp(48),Gravity.TOP or Gravity.END))
        }
        warning(if(input) { if(relative) "Trackpad · Two fingers scroll" else "Touch to click · Hold for right click" }
            else if(!native && click) "Preview · Tap to click" else "View only")
        handler.post(tick)
    }
    private fun fit(w:Int,h:Int) {
        val frame=screen ?: return
        size=w to h
        if(frame.width==0 || frame.height==0) return
        val scale=minOf(frame.width.toDouble()/w,frame.height.toDouble()/h)
        for(v in listOfNotNull(surface,pad)) {
            val width=(w*scale).toInt(); val height=(h*scale).toInt()
            if(v.width!=width || v.height!=height) v.layoutParams=FrameLayout.LayoutParams(width,height,Gravity.CENTER)
        }
    }
    private fun endStream() {
        val old=player
        player=null
        if(old!=null) { send("stopStream"); old.close() }
    }
    private fun stopMedia() {
        pad?.release()
        handler.removeCallbacks(next); handler.removeCallbacks(tick)
        endStream()
        screen=null; pad=null; surface=null; image=null; size=null
        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    }
    private fun fallback(text:String) {
        native=false; tablet=false; fullscreen=false
        workspace(); warning(text)
    }
    private fun keyboard() {
        val names=listOf("Type text","Return","Esc","Tab","Delete","↑","↓","←","→","⌘ C","⌘ V","⌘ Tab","⌘ Space")
        options("Keyboard",names) { i->
            if(i==0) prompt("Type on Mac") { send("text","_0" to it.take(4096)) }
            else send("key","code" to listOf(0,36,53,48,51,126,125,123,124,8,9,48,49)[i],"modifiers" to if(i>=9) 0x100000 else 0)
        }
    }
    override fun dispatchKeyEvent(event:KeyEvent):Boolean {
        if(connected && tab=="Desktop" && player?.shown==true && "androidInputV1" in flags) {
            keyForMac(event)?.let { (key,mods) ->
                if(event.action==KeyEvent.ACTION_DOWN) send("key","code" to key,"modifiers" to mods)
                return true
            }
        }
        return super.dispatchKeyEvent(event)
    }
    private val previews=PreviewDecoder()
    override fun picture(jpeg:ByteArray) {
        val target=image ?: return
        previews.decode {
            val bitmap=try {
                val bounds=BitmapFactory.Options().apply { inJustDecodeBounds=true }
                BitmapFactory.decodeByteArray(jpeg,0,jpeg.size,bounds)
                require(bounds.outWidth in 1..2048 && bounds.outHeight in 1..2048)
                BitmapFactory.decodeByteArray(jpeg,0,jpeg.size)
            } catch (_:Exception) { null }
            handler.post {
                if(image!==target) return@post
                if(bitmap==null) return@post previewFailed("Could not decode the preview.")
                target.setImageBitmap(bitmap)
                fit(bitmap.width,bitmap.height)
                handler.removeCallbacks(next)
                handler.postDelayed(next,130)
            }
        }
    }
    override fun previewFailed(text:String) {
        if(image==null) return
        image?.setImageDrawable(null); warning(text)
        handler.removeCallbacks(next); handler.postDelayed(next,2000)
    }
    private fun show(v:View) {
        content.removeAllViews()
        content.addView(v,FrameLayout.LayoutParams(-1,-1))
    }
    override fun directory(path:String,entries:List<Entry>) {
        if(tab!="Files") return
        this.path=path
        note.visibility=View.GONE
        val list=col(16)
        list.addView(row().apply {
            if(path.isNotEmpty()) addView(icon(R.drawable.ic_back,"Up one folder") { client?.list(path.substringBeforeLast('/',"")) })
            flex(label(path.ifEmpty { "Shared files" },24))
            addView(icon(R.drawable.ic_refresh,"Refresh") { client?.list(path) })
        })
        list.space(12)
        if(entries.isEmpty()) list.addView(label("This folder is empty",16,dim))
        entries.forEach { item->
            list.addView(row().apply {
                background=box(card,16)
                setPadding(dp(16),dp(10),dp(8),dp(10))
                addView(glyph(if(item.folder) R.drawable.files else R.drawable.ic_document).apply {
                    background=box(tint,24); setPadding(dp(10))
                },dp(44),dp(44))
                space(16)
                flex(col().apply {
                    addView(label(item.name,16,ink,true))
                    addView(label(if(item.folder) "Folder" else android.text.format.Formatter.formatFileSize(context,item.size),14,dim))
                })
                if(item.folder) {
                    addView(glyph(R.drawable.ic_forward,dim),dp(24),dp(24))
                    setOnClickListener { client?.list(item.path) }
                } else addView(icon(R.drawable.ic_save,"Save "+item.name) { choose(item) })
            })
            list.space(4)
        }
        list.space(88)
        show(FrameLayout(this).apply {
            addView(scroll(list),-1,-1)
            val fab=com.google.android.material.floatingactionbutton.ExtendedFloatingActionButton(skin).apply {
                setText(R.string.upload); contentDescription=getString(R.string.upload_root)
                setIconResource(R.drawable.ic_upload)
                setOnClickListener { choose(null) }
            }
            addView(fab,FrameLayout.LayoutParams(-2,-2,Gravity.BOTTOM or Gravity.END).apply { setMargins(dp(24)) })
        })
    }
    private var pendingTablet:String?=null
    private fun extend() {
        val screen=resources.displayMetrics
        val (w,h)=desktopSize(screen.widthPixels,screen.heightPixels)
        confirm("Create a $w × $h extended Mac display?") {
            val request=control("tabletDesktop",mapOf("width" to w,"height" to h))
            pendingTablet=request["control"].asJsonObject["_0"].asJsonObject["id"].asString
            client?.request(request)
            warning("Creating display…")
        }
    }
    private var newVolume=0.0
    private val volumeCommit=Runnable { client?.request(control("volume",newVolume)) }
    private fun controls(state:JsonObject?) {
        val panel=col(if(layout.split) 24 else 16)
        val left=col()
        val right=if(layout.split) col() else left
        fun group(container:LinearLayout,title:String):LinearLayout {
            container.addView(label(title,20,ink,true)); container.space(10)
            val block=col(12).apply { background=box(card,24) }
            container.addView(block); container.space(22)
            return block
        }
        val quick=group(left,"Quick actions")
        val system=listOf("Spotlight" to "spotlight","Mission Control" to "missionControl","Show desktop" to "showDesktop",
            "Switch app" to "switchApp","App windows" to "appWindows","Screenshot" to "screenshot",
            "Dimmer" to "brightnessDown","Brighter" to "brightnessUp","Lock Mac" to "lock","Sleep" to "sleep")
        val icons=listOf(R.drawable.ic_search,R.drawable.ic_windows,R.drawable.desktop,R.drawable.ic_switch,
            R.drawable.ic_apps,R.drawable.ic_camera,R.drawable.ic_dim,R.drawable.ic_sun,R.drawable.ic_lock,R.drawable.ic_sleep)
        system.withIndex().chunked(2).forEach { items ->
            quick.addView(row().apply {
                for((index,item) in items) {
                    val (title,id)=item
                    val run={ client?.request(control("system",id)); Unit }
                    if(index%2==1) space(8)
                    flex(button(title) {
                        if(id=="lock" || id=="sleep") confirm("$title?",run) else run()
                    }.apply {
                        setIconResource(icons[index])
                        iconGravity=MaterialButton.ICON_GRAVITY_TOP
                        iconSize=dp(22); iconPadding=dp(6)
                        iconTint=ColorStateList.valueOf(blue)
                        setPadding(dp(4),dp(12),dp(4),dp(12))
                        minHeight=dp(78); cornerRadius=dp(18)
                        backgroundTintList=ColorStateList.valueOf(role(Material.attr.colorSurfaceContainerLowest))
                        setTextColor(ink)
                    })
                }
            })
        }
        val sound=group(right,"Sound")
        sound.addView(row().apply {
            gravity=Gravity.CENTER
            addView(icon(R.drawable.ic_previous,"Previous") { client?.request(control("system","previousTrack")) })
            space(16)
            addView(icon(R.drawable.ic_play,"Play or pause") { client?.request(control("system","playPause")) }.apply {
                background=box(tint,24); iconTint=ColorStateList.valueOf(blue)
            })
            space(16)
            addView(icon(R.drawable.ic_skip,"Next") { client?.request(control("system","nextTrack")) })
        })
        val muted=state?.get("muted")?.asBoolean==true
        sound.addView(row().apply {
            addView(icon(R.drawable.ic_speaker,if(muted) "Unmute" else "Mute") { client?.request(control("mute",!muted)) }
                .apply { alpha=if(muted) 0.5f else 1f })
            flex(Slider(skin).apply {
                contentDescription="Mac volume"
                value=(state?.get("volume")?.asFloat ?: 0f).coerceIn(0f,1f)
                setLabelFormatter { value -> java.text.NumberFormat.getPercentInstance().format(value) }
                addOnChangeListener { _,level,fromUser ->
                    if(fromUser) {
                        handler.removeCallbacks(volumeCommit)
                        newVolume=level.toDouble()
                        handler.postDelayed(volumeCommit,180)
                    }
                }
            })
        })
        val outputs=state?.getAsJsonArray("audioOutputs")?.map { it.asJsonObject }.orEmpty()
        if(outputs.isNotEmpty()) sound.addView(button("Audio output") {
            options("Audio output",outputs.map { it["name"].asString }) { client?.request(control("audioOutput",outputs[it]["id"].asString)) }
        })
        val apps=group(right,"Mac apps")
        state?.getAsJsonArray("apps")?.take(80)?.forEach { entry ->
            val app=entry.asJsonObject
            apps.addView(button(app["name"].asString) { client?.request(control("activateApp",app["pid"].asInt)) })
        }
        val installed=state?.getAsJsonArray("installedApps")?.map { it.asJsonObject }.orEmpty()
        if(installed.isNotEmpty()) apps.addView(button("Open another app",true) {
            options("Open app",installed.map { it["name"].asString }) { client?.request(control("launchApp",installed[it]["bundleID"].asString)) }
        })
        right.addView(textAction("Refresh controls") { send("requestControls") })
        if(layout.split) panel.addView(row().apply {
            gravity=Gravity.TOP
            flex(left); space(24); flex(right)
        }) else panel.addView(left)
        show(scroll(panel))
    }
    private var terminalRows=listOf<JsonObject>()
    private var activeTerminal:String?=null
    private val history=StringBuilder()
    private var console:TextView?=null
    private var outputScroll:ScrollView?=null
    private fun attach(id:String) {
        activeTerminal=id
        history.clear()
        terminals()
        send("attachTerminal","id" to id)
        send("resizeTerminal","id" to id,"columns" to ((resources.configuration.screenWidthDp-if(layout.split) 402 else if(wide) 128 else 48)/8).coerceIn(30,200),"rows" to 32)
    }
    private fun typeIn(text:String) {
        val id=activeTerminal ?: return
        val bytes=text.toByteArray()
        if(bytes.size>16384) return warning("Input exceeds 16 KiB.")
        send("terminalInput","id" to id,"bytes" to Base64.getEncoder().encodeToString(bytes))
    }
    private fun terminals() {
        console=null; outputScroll=null
        val list=col(16)
        list.addView(label("Sessions",22))
        list.space(12)
        list.addView(button("New terminal",true) { creating=true; send("createTerminal","kind" to "shell","title" to "") }.apply { setIconResource(R.drawable.ic_add); iconTint=ColorStateList.valueOf(onAccent); iconGravity=MaterialButton.ICON_GRAVITY_TEXT_START })
        if(terminalRows.isEmpty()) list.addView(label("No sessions yet. Start a shell on your Mac.",15,dim))
        for(info in terminalRows) {
            val id=info["id"].asString
            val title=info["title"].asString
            val running=info["isRunning"].asBoolean
            list.space(8)
            list.addView(row().apply {
                background=box(if(id==activeTerminal) tint else card,16); setPadding(dp(12))
                flex(col().apply {
                    addView(label(title,16,ink,true)); addView(label(if(running) "Running" else "Ended",13,dim))
                    setOnClickListener { attach(id) }
                })
                addView(icon(R.drawable.ic_more,"Session options") {
                    options(title,listOf("Open","Rename",if(running) "End session" else "Remove")) { item->
                        when(item) {
                            0 -> attach(id)
                            1 -> prompt("Session name") { send("renameTerminal","id" to id,"title" to it.take(80)) }
                            else -> confirm("Close $title?") {
                                if(activeTerminal==id) activeTerminal=null
                                send("closeTerminal","id" to id)
                            }
                        }
                    }
                })
            })
        }
        val panel=col(8)
        val id=activeTerminal
        if(id==null) panel.addView(label("Select a terminal to resume it.",16,dim))
        else {
            if(!layout.split) panel.addView(textAction("All sessions") { activeTerminal=null; terminals() })
            val text=label(history.toString(),13,Color.rgb(212,241,229)).apply {
                typeface=Typeface.MONOSPACE; setTextIsSelectable(true); setPadding(dp(12))
            }
            console=text
            val output=scroll(text).apply { background=box(Color.rgb(12,23,34),12) }
            outputScroll=output
            panel.flex(output)
            panel.addView(strip("Ctrl C" to {typeIn("\u0003")},"Tab" to {typeIn("\t")},"Esc" to {typeIn("\u001b")},
                "↑" to {typeIn("\u001b[A")},"↓" to {typeIn("\u001b[B")},"Enter" to {typeIn("\r")}))
            val cmd=field("Command")
            fun submit() { typeIn(cmd.text.toString()+"\r"); cmd.text?.clear() }
            cmd.setOnEditorActionListener { _,_,_-> submit(); true }
            panel.addView(row().apply { flex(cmd); space(6); addView(button("Send",true){ submit() }) })
        }
        if(layout.split) show(row().apply {
            addView(scroll(list),dp(244),-1); addView(panel,LinearLayout.LayoutParams(0,-1,1f))
        }) else show(if(id==null) scroll(list) else panel)
    }
    private val ansi=Regex("\u001b(?:\\[[0-?]*[ -/]*[@-~]|\\][^\u0007]*\u0007)")
    private var renderPending=false
    private val renderConsole=Runnable {
        renderPending=false
        if(connected && tab=="Terminal") {
            console?.text=history.toString()
            outputScroll?.post { outputScroll?.fullScroll(View.FOCUS_DOWN) }
        }
    }
    override fun media(frame:Media) {
        if(frame !is ConsoleBytes) {
            player?.accept(frame)
        } else if(activeTerminal.equals(frame.id.toString(),true)) {
            if(frame.reset) history.clear()
            history.append(frame.data.decodeToString().replace(ansi,"").replace("\r",""))
            if(history.length>64000) history.delete(0,history.length-64000)
            if(!renderPending) {
                renderPending=true
                handler.postDelayed(renderConsole,30)
            }
        }
    }
    override fun event(frame:JsonObject) {
        runCatching {
            when {
                frame.has("terminals") -> {
                    val before=terminalRows.map { it["id"].asString }
                    terminalRows=frame["terminals"].asJsonObject["_0"].asJsonArray.map { it.asJsonObject }
                    if(tab=="Terminal") {
                        val created=terminalRows.firstOrNull { it["id"].asString !in before }
                        if(terminalRows.none { it["id"].asString==activeTerminal }) activeTerminal=null
                        if(created!=null && creating) { creating=false; attach(created["id"].asString) }
                        else terminals()
                    }
                }
                frame.has("controls") && tab=="Controls" -> controls(frame["controls"].asJsonObject["_0"].asJsonObject)
                frame.has("controlResult") -> {
                    val result=frame["controlResult"].asJsonObject["_0"].asJsonObject
                    val error=result.get("error")?.asString
                    if(result["id"].asString.equals(pendingTablet,true)) {
                        pendingTablet=null
                        if(error==null && tab=="Desktop") { tablet=true; native=true; workspace() }
                    }
                    if(error!=null) warning(error) else if(tab=="Controls") send("requestControls")
                }
            }
        }.onFailure { warning("This response needs a newer version of Trunkline.") }
    }
    private var creating=false
}
