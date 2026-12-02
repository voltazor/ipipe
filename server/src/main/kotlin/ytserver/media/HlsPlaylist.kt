package ytserver.media

import java.io.IOException
import java.nio.file.Files
import java.nio.file.Path

data class PlaylistStats(val segments: Int, val seconds: Double, val ended: Boolean)

object HlsPlaylist {
    const val FILE_NAME = "index.m3u8"

    fun stats(text: String): PlaylistStats {
        var segments = 0
        var seconds = 0.0
        var ended = false
        for (line in text.lineSequence()) {
            when {
                line.startsWith("#EXTINF:") -> {
                    segments++
                    seconds += line.substring(8).substringBefore(',').toDoubleOrNull() ?: 0.0
                }
                line.startsWith("#EXT-X-ENDLIST") -> ended = true
            }
        }
        return PlaylistStats(segments, seconds, ended)
    }

    /**
     * A playlist without `#EXT-X-ENDLIST` looks like a live event, which AVPlayer starts at the live edge.
     * `#EXT-X-START` makes it start at the beginning instead. Finished playlists are returned unchanged.
     */
    fun startAtBeginning(text: String): String =
        if ("#EXT-X-ENDLIST" in text || "#EXT-X-START" in text) text
        else text.replaceFirst("#EXTM3U\n", "#EXTM3U\n#EXT-X-START:TIME-OFFSET=0\n")

    /** Null while ffmpeg has not written a playlist yet. */
    fun read(dir: Path): PlaylistStats? = try {
        stats(Files.readString(dir.resolve(FILE_NAME)))
    } catch (_: IOException) {
        null
    }
}
