package trunkline

import java.awt.Color
import java.awt.Robot
import javax.imageio.ImageIO
import javax.swing.*

/** Only run under an isolated virtual display. */
fun main() {
    check(System.getenv("DISPLAY") != null && System.getProperty("os.name") == "Linux")
    val screen = PrimaryScreen()
    val frame = JFrame()
    try {
        SwingUtilities.invokeAndWait {
            frame.isUndecorated = true
            frame.contentPane.background = Color.RED
            frame.size = screen.size
            frame.isVisible = true
        }
        Robot().waitForIdle()
        Thread.sleep(500)
        val image = ImageIO.read(screen.frame().inputStream())
        check(Color(image.getRGB(image.width / 2, image.height / 2)).red > 220)
        check(maxOf(image.width, image.height) <= 1440)
        println("X11 screen capture passed")
    } finally { SwingUtilities.invokeAndWait { frame.dispose() } }
}
