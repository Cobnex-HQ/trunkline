package trunkline

import java.awt.*
import java.awt.datatransfer.StringSelection
import java.awt.event.*
import java.awt.image.BufferedImage
import java.io.ByteArrayInputStream
import java.net.*
import java.nio.file.*
import java.util.*
import java.util.prefs.Preferences
import javax.imageio.ImageIO
import javax.swing.*
import javax.swing.border.EmptyBorder

private fun button(title: String, run: () -> Unit) = JButton(title).apply { addActionListener { run() } }
private fun row(vararg items: Component) = JPanel(FlowLayout(FlowLayout.LEADING, 8, 6)).apply { items.forEach { add(it) } }
private fun column(vararg items: Component) = JPanel().apply {
    layout = BoxLayout(this, BoxLayout.Y_AXIS)
    items.forEach { add(it) }
}
private fun title(value: String) = JLabel(value).apply { putClientProperty("html.disable", true); font = font.deriveFont(Font.BOLD, 23f) }

private class ScreenView(val click: (Double, Double) -> Unit) : JPanel() {
    var bitmap: BufferedImage? = null
    private var rect = Rectangle()
    init {
        background = Color(15, 21, 33)
        addMouseListener(object : MouseAdapter() {
            override fun mouseClicked(e: MouseEvent) {
                if (bitmap != null && rect.contains(e.point) && SwingUtilities.isLeftMouseButton(e))
                    click((e.x - rect.x).toDouble()/rect.width, (e.y - rect.y).toDouble()/rect.height)
            }
        })
    }
    override fun paintComponent(g: Graphics) {
        super.paintComponent(g)
        val b = bitmap ?: return
        val scale = minOf(width.toDouble()/b.width, height.toDouble()/b.height)
        val w = (b.width * scale).toInt()
        val h = (b.height * scale).toInt()
        rect = Rectangle((width - w)/2, (height - h)/2, w, h)
        g.drawImage(b, rect.x, rect.y, w, h, null)
    }
}

private class Workspace : JPanel(BorderLayout()), Viewer {
    private val note = JLabel("Use the pairing link from the computer you want to control.").apply { putClientProperty("html.disable", true) }
    private val link = JTextField(36)
    private val pass = JPasswordField(18)
    private val vpn = JTextField(18)
    private var client: Client? = null
    private var clicks = false
    private val screen = ScreenView { x, y -> if (clicks) client?.click(x, y) }
    private val content = JPanel(BorderLayout())
    private val previews = PreviewDecoder()
    private var generation = 0L
    private val next = javax.swing.Timer(130) { client?.preview() }.apply { isRepeats = false }
    init { login() }
    private fun login() {
        next.stop()
        client?.close()
        client = null
        removeAll()
        content.removeAll()
        screen.bitmap = null
        val connect = button("Connect") {
            if (client != null) return@button
            val code = String(pass.password)
            pass.text = ""
            note.text = "Verifying host…"
            val current = Client(this) { SwingUtilities.invokeLater(it) }
            client = current
            current.start(link.text, code, "Trunkline Desktop", vpn.text) { pin ->
                val prefs = Preferences.userRoot().node("com/trunkline/identities")
                val value = prefs.get(pin, null)?.let(UUID::fromString) ?: UUID.randomUUID()
                prefs.put(pin, value.toString())
                prefs.flush()
                value
            }
        }
        fun stream(pair: Boolean) {
            val host = runCatching { Pairing.parse(link.text).routed(vpn.text).host }.getOrNull()
                ?: return warning("Enter the pairing link for your Sunshine computer.")
            if (JOptionPane.showConfirmDialog(this, "Open Moonlight for $host? Sunshine controls input and audio separately.",
                    "Streaming", JOptionPane.YES_NO_OPTION) != JOptionPane.YES_OPTION) return
            runCatching { Streaming.launch(host, pair) }.onSuccess { process ->
                note.text = "Moonlight launched"
                process.onExit().thenAccept {
                    if (it.exitValue() != 0) SwingUtilities.invokeLater { warning("Check Moonlight installation, pairing and the Desktop app.") }
                }
            }.onFailure { warning("Install Moonlight and check the host address.") }
        }
        add(column(row(title("Connect to a computer")), row(JLabel("Pairing link"), link),
            row(JLabel("Optional VPN IPv4"), vpn),
            row(JLabel("Passcode"), pass, connect, button("Cancel") { status("Disconnected", false) }),
            row(button("Pair Moonlight") { stream(true) }, button("Stream Desktop · 60 FPS") { stream(false) }),
            row(note)), BorderLayout.NORTH)
        revalidate()
        repaint()
    }
    override fun status(text: String, connected: Boolean) { login(); note.text = text }
    override fun ready(name: String, preview: Boolean, clicks: Boolean, files: Boolean) {
        removeAll()
        this.clicks = clicks
        val tools = row(title(name), button("Disconnect") { status("Disconnected", false) })
        fun desktop() {
            generation++
            screen.bitmap = null
            content.removeAll()
            content.add(screen)
            content.revalidate()
            content.repaint()
            note.text = if (clicks) "Click anywhere on the shared screen." else "View only"
            next.restart()
        }
        fun browse() {
            next.stop()
            content.removeAll()
            content.repaint()
            note.text = "Loading shared files…"
            client?.list("")
        }
        if (preview) tools.add(button("Desktop") { desktop() })
        if (files) tools.add(button("Shared files") { browse() })
        add(tools, BorderLayout.NORTH)
        add(content)
        add(note, BorderLayout.SOUTH)
        if (preview) desktop() else browse()
        revalidate()
        repaint()
    }
    override fun directory(path: String, entries: List<Entry>) {
        if (screen.parent == content) return
        val rows = JPanel(GridLayout(0, 1, 0, 3))
        rows.add(button("Refresh") { client?.list(path) })
        rows.add(button("Upload to shared root…") {
            val session = client ?: return@button
            val chooser = JFileChooser()
            if (chooser.showOpenDialog(this) == JFileChooser.APPROVE_OPTION && session === client) {
                val file = chooser.selectedFile
                runCatching { client?.upload(file.name, file.length(), file.inputStream()) }
                    .onFailure { warning("Cannot open this file.") }
            }
        })
        if (path.isNotEmpty()) rows.add(button("Up one folder") { client?.list(path.substringBeforeLast('/', "")) })
        entries.forEach { item ->
            val line = button(if (item.folder) "▸  " + item.name else "    ${item.name}   ·   ${item.size} B") {
                if (item.folder) client?.list(item.path)
                else if (validLeaf(item.name)) {
                    val session = client ?: return@button
                    val chooser = JFileChooser().apply { selectedFile = java.io.File(item.name) }
                    if (chooser.showSaveDialog(this) == JFileChooser.APPROVE_OPTION && session === client) {
                        val target = chooser.selectedFile.toPath().toAbsolutePath()
                        runCatching {
                            require(Files.notExists(target, LinkOption.NOFOLLOW_LINKS))
                            val tmp = Files.createTempFile(target.parent, ".trunkline-", ".part")
                            session.downloadStaged(item.path, Files.newOutputStream(tmp)) { ok ->
                                try { if (ok) Files.move(tmp, target) } finally { Files.deleteIfExists(tmp) }
                            }
                        }.onFailure { warning("Choose a new writable filename.") }
                    }
                }
            }
            line.horizontalAlignment = SwingConstants.LEADING
            rows.add(line)
        }
        note.text = "Shared files / $path   ·   ${entries.size} items"
        content.removeAll()
        content.add(JScrollPane(JPanel(BorderLayout()).apply { add(rows, BorderLayout.NORTH) }))
        content.revalidate()
        content.repaint()
    }
    override fun picture(jpeg: ByteArray) {
        if (screen.parent != content) return
        val token = generation
        previews.decode {
            val bitmap = try {
                javax.imageio.stream.MemoryCacheImageInputStream(ByteArrayInputStream(jpeg)).use { input ->
                    val reader = ImageIO.getImageReadersByFormatName("JPEG").next()
                    try {
                        reader.input = input
                        require(reader.getWidth(0) in 1..2048 && reader.getHeight(0) in 1..2048)
                        reader.read(0)
                    } finally { reader.dispose() }
                }
            } catch (_: Exception) { null }
            SwingUtilities.invokeLater {
                if (token != generation || screen.parent != content) return@invokeLater
                if (bitmap == null) return@invokeLater previewFailed("Unable to display this frame.")
                screen.bitmap = bitmap
                screen.repaint()
                next.restart()
            }
        }
    }
    override fun previewFailed(text: String) {
        screen.bitmap = null
        screen.repaint()
        if (screen.parent == content) {
            warning(text)
            next.initialDelay = 2000
            next.restart()
            next.initialDelay = 130
        }
    }
    override fun warning(text: String) { note.text = text }
}

private class Sharing : JPanel(BorderLayout()) {
    private var host: Host? = null
    private val note = JLabel("Share a display with one approved viewer.")
    private val link = JTextField(42).apply { isEditable = false }
    private val code = JLabel()
    private val clicks = JCheckBox("Allow left clicks")
    private var folder: Path? = null
    private val shareFiles = button("Select exchange folder…") {
        val dialog = JFileChooser().apply { fileSelectionMode = JFileChooser.DIRECTORIES_ONLY }
        if (dialog.showOpenDialog(this) == JFileChooser.APPROVE_OPTION) {
            folder = dialog.selectedFile.toPath().toRealPath()
            note.text = "Read and upload files in $folder"
        }
    }
    private val screens = JComboBox(displays())
    private val displayTools = row(JLabel("Display"), screens, button("Refresh") {
        if (host == null) screens.model = DefaultComboBoxModel(displays())
    }).apply {
        if (System.getProperty("os.name").startsWith("Windows")) add(button("Virtual monitors…") {
            if (host == null) WindowsDisplays.configure(this@Sharing) { warning(it) }
        })
    }
    private val addresses = JComboBox(Collections.list(NetworkInterface.getNetworkInterfaces())
        .flatMap { Collections.list(it.inetAddresses) }
        .filter { it is Inet4Address && privateNetwork(it) }.map { it.hostAddress }.toTypedArray())
    private val toggle = JButton("Start sharing")
    init {
        toggle.addActionListener { if (host != null) stop() else start() }
        add(column(row(title("Share this computer")), row(note), row(JLabel("LAN or VPN"), addresses, clicks, toggle),
            displayTools, row(shareFiles, button("Clear folder") {
                if (host == null) { folder = null; note.text = "File sharing off" }
            }),
            row(JLabel("Pairing link"), link, button("Copy") {
                if (link.text.isNotEmpty()) Toolkit.getDefaultToolkit().systemClipboard.setContents(StringSelection(link.text), null)
            }), row(JLabel("Passcode"), code),
            row(button("Sunshine pairing…") {
                runCatching { Desktop.getDesktop().browse(URI("https://localhost:47990/")) }
                    .onFailure { warning("Open the Sunshine settings on this computer.") }
            }, JLabel("Sunshine controls streaming access independently.")),
            row(JLabel("Give these details only to someone you trust. Keep this window open."))), BorderLayout.NORTH)
    }
    private fun start() {
        val address = addresses.selectedItem as? String ?: return warning("Connect this computer to a private network.")
        val input = clicks.isSelected
        val display = screens.selectedItem as? DisplayChoice ?: return warning("Choose a display.")
        try {
            lateinit var instance: Host
            instance = Host(InetAddress.getByName(address), PrimaryScreen(display.device), input, { remote ->
                var allowed = false
                SwingUtilities.invokeAndWait {
                    val mode = if (input) "view and click" else "view"
                    val access = folder?.let { " and read and upload files in $it" } ?: ""
                    allowed = host === instance && JOptionPane.showConfirmDialog(this,
                        "Allow $remote to $mode display $display$access?", "Incoming connection",
                        JOptionPane.YES_NO_OPTION) == JOptionPane.YES_OPTION
                    if (allowed) code.text = "Hidden while sharing"
                }
                allowed
            }, { text -> SwingUtilities.invokeLater {
                if (host === instance) {
                    if (text.startsWith("Sharing stopped")) stop()
                    else if (text.startsWith("Waiting")) code.text = instance.passcode
                    note.text = text
                }
            } }, folder)
            displayTools.components.forEach { it.isEnabled = false }
            shareFiles.isEnabled = false
            host = instance
            clicks.isEnabled = false
            addresses.isEnabled = false
            link.text = instance.link
            code.text = instance.passcode
            note.text = "Waiting for a viewer"
            toggle.text = "Stop sharing"
            instance.start()
        } catch (_: Exception) { stop(); warning("Screen sharing unavailable. Check screen permissions or use an X11 session.") }
    }
    private fun warning(text: String) { note.text = text }
    fun stop() {
        host?.close()
        displayTools.components.forEach { it.isEnabled = true }
        shareFiles.isEnabled = true
        folder = null
        host = null
        link.text = ""
        code.text = ""
        clicks.isEnabled = true
        addresses.isEnabled = true
        toggle.text = "Start sharing"
        note.text = "Sharing stopped"
    }
}

fun main() = SwingUtilities.invokeLater {
    UIManager.setLookAndFeel(UIManager.getSystemLookAndFeelClassName())
    val sharing = Sharing()
    val tabs = JTabbedPane().apply {
        border = EmptyBorder(14,14,14,14)
        addTab("Connect", Workspace())
        addTab("Share", sharing)
    }
    JFrame("Trunkline").apply {
        defaultCloseOperation = JFrame.EXIT_ON_CLOSE
        addWindowListener(object : WindowAdapter() { override fun windowClosing(e: WindowEvent) = sharing.stop() })
        contentPane = tabs
        minimumSize = Dimension(740, 480)
        setSize(960, 660)
        setLocationRelativeTo(null)
        isVisible = true
    }
}
