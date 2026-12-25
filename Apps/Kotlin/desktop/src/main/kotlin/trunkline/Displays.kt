package trunkline

import java.awt.GraphicsDevice
import java.awt.GraphicsEnvironment
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardOpenOption
import javax.swing.*

data class DisplayChoice(val device: GraphicsDevice) {
    override fun toString(): String {
        val b = device.defaultConfiguration.bounds
        return "${device.iDstring} · ${b.width}×${b.height} at ${b.x}, ${b.y}"
    }
}

fun displays() = GraphicsEnvironment.getLocalGraphicsEnvironment().screenDevices.map(::DisplayChoice).toTypedArray()

object WindowsDisplays {
    fun command(count: Int): ByteArray {
        require(count in 1..4)
        return "SETDISPLAYCOUNT $count\u0000".toByteArray(Charsets.UTF_16LE)
    }
    // Only the local Share tab may call the installed VirtualDrivers driver.
    fun configure(owner: JPanel, update: (String) -> Unit) {
        val count = JOptionPane.showInputDialog(owner,
            "Set the total number of virtual monitors in Virtual Display Driver.\nThis saves the setting and restarts that driver. Windows may rearrange windows.",
            "Virtual monitors", JOptionPane.WARNING_MESSAGE, null, arrayOf(1,2,3,4), 1) as? Int ?: return
        kotlin.concurrent.thread(isDaemon = true) {
            val result = runCatching {
                val pipe = Path.of("""\\.\pipe\MTTVirtualDisplayPipe""")
                Files.newOutputStream(pipe, StandardOpenOption.WRITE).use { it.write(command(count)) }
                "Request sent. Check Windows Display settings, then refresh the display list."
            }.getOrElse { "Cannot reach Virtual Display Driver. Check its installation and permissions." }
            SwingUtilities.invokeLater { update(result) }
        }
    }
}
