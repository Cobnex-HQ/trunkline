package trunkline

import java.io.File

/** Pass only the address to Moonlight. Sunshine has its own trust and pairing flow. */
object Streaming {
    fun command(host: String, pair: Boolean): List<String> {
        require(host.matches(Regex("[a-zA-Z0-9][a-zA-Z0-9.-]{0,252}")))
        return if (pair) listOf("pair",host)
        else listOf("stream",host,"Desktop","--fps","60","--audio-config","stereo")
    }
    fun launch(host: String, pair: Boolean): Process {
        val candidates = listOf("/usr/bin/moonlight","/usr/local/bin/moonlight","/usr/bin/moonlight-qt",
            "/Applications/Moonlight.app/Contents/MacOS/Moonlight") +
            listOfNotNull(System.getenv("ProgramFiles"), System.getenv("ProgramFiles(x86)")).map { "$it/Moonlight Game Streaming/Moonlight.exe" }
        val binary = candidates.map(::File).firstOrNull { it.isFile && it.canExecute() }
        val prefix = if (binary != null) listOf(binary.absolutePath)
            else if (File("/usr/bin/flatpak").canExecute()) listOf("/usr/bin/flatpak","run","com.moonlight_stream.Moonlight")
            else error("Install Moonlight on this computer.")
        return ProcessBuilder(prefix + command(host, pair)).redirectOutput(ProcessBuilder.Redirect.DISCARD)
            .redirectError(ProcessBuilder.Redirect.DISCARD).start()
    }
}
