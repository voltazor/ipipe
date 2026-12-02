package ytserver.media

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.future.await
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import org.slf4j.LoggerFactory
import ytserver.Config
import ytserver.jobs.JobError
import java.io.IOException
import java.nio.file.Files
import java.nio.file.Path

/**
 * Real pipeline: one `yt-dlp -J` extraction, then two yt-dlp downloads (video, audio) streamed through
 * named pipes into a single ffmpeg that remuxes (no transcoding) into fMP4 HLS. The playlist is an
 * EVENT playlist that grows during the download and gets `#EXT-X-ENDLIST` when ffmpeg finishes.
 */
class YtDlpPipeline(private val config: Config) : Pipeline {
    private val log = LoggerFactory.getLogger(YtDlpPipeline::class.java)
    private val json = Json { ignoreUnknownKeys = true }

    // H.264 + stereo AAC over plain HTTPS: AVPlayer plays it natively, so ffmpeg only copies streams.
    private val format =
        "bv[vcodec^=avc1][height<=${config.maxHeight}][protocol=https]" +
            "+ba[acodec^=mp4a][audio_channels<=?2][protocol=https]"

    private val ytDlp = listOf(
        config.ytDlpBin, "--no-playlist", "--no-warnings",
        "--extractor-args", "youtubepot-bgutilhttp:base_url=${config.potUrl}",
    )

    override suspend fun run(videoId: String, dir: Path, onUpdate: (PipelineUpdate) -> Unit) {
        val info = extract(videoId, dir)
        onUpdate(PipelineUpdate.Info(info.duration, info.video.height, info.title, info.channel))
        remux(dir, info, onUpdate)
    }

    private suspend fun extract(videoId: String, dir: Path): Info {
        val infoFile = dir.resolve(INFO_FILE)
        val errFile = dir.resolve("extract.log")
        val process = ProcessBuilder(ytDlp + listOf("-J", "-f", format, "https://www.youtube.com/watch?v=$videoId"))
            .directory(dir.toFile())
            .redirectOutput(infoFile.toFile())
            .redirectError(errFile.toFile())
            .start()
        val exit = try {
            process.onExit().await().exitValue()
        } finally {
            process.killTree()
        }
        if (exit != 0) {
            val stderr = tail(errFile)
            log.warn("extraction of {} failed (exit {}):\n{}", videoId, exit, stderr)
            throw PipelineException(classifyYtDlpError(stderr))
        }
        Files.deleteIfExists(errFile)
        val raw = withContext(Dispatchers.IO) { json.decodeFromString<RawInfo>(Files.readString(infoFile)) }
        if (raw.isLive == true || raw.liveStatus == "is_live" || raw.liveStatus == "is_upcoming") {
            throw PipelineException(JobError("live_unsupported", "Live streams are not supported"))
        }
        val formats = raw.requestedFormats
        if (formats == null || formats.size != 2) {
            throw PipelineException(JobError("no_compatible_format", "No separate H.264 video and AAC audio streams"))
        }
        return Info(raw.duration, formats[0], formats[1], raw.title, raw.channel ?: raw.uploader)
    }

    private suspend fun remux(dir: Path, info: Info, onUpdate: (PipelineUpdate) -> Unit) = coroutineScope {
        val fifos = listOf("video.fifo", "audio.fifo")
        val logs = listOf("video.log", "audio.log", "ffmpeg.log")
        makeFifos(dir, fifos)

        // The shell opens the FIFO in the child. Redirecting from the JVM would block this thread
        // until ffmpeg opens the other end.
        fun download(formatId: String, fifo: String, logFile: String) = ProcessBuilder(
            listOf("sh", "-c", "exec \"$@\" > \"$0\"", fifo) +
                ytDlp + listOf("--load-info-json", INFO_FILE, "-f", formatId, "-q", "--no-progress", "-o", "-"),
        ).directory(dir.toFile()).redirectError(dir.resolve(logFile).toFile()).start()

        val processes = mutableListOf<Process>()
        try {
            processes += download(info.video.formatId, fifos[0], logs[0])
            processes += download(info.audio.formatId, fifos[1], logs[1])
            val ffmpeg = ProcessBuilder(
                config.ffmpegBin, "-hide_banner", "-loglevel", "warning", "-nostats", "-progress", "pipe:1",
                "-thread_queue_size", "1024", "-i", fifos[0],
                "-thread_queue_size", "1024", "-i", fifos[1],
                "-map", "0:v:0", "-map", "1:a:0", "-c", "copy",
                "-f", "hls", "-hls_time", "6", "-hls_list_size", "0", "-hls_playlist_type", "event",
                "-hls_segment_type", "fmp4", "-hls_fmp4_init_filename", "init.mp4",
                "-hls_segment_filename", "seg_%05d.m4s", "-hls_flags", "independent_segments",
                HlsPlaylist.FILE_NAME,
            ).directory(dir.toFile()).redirectError(dir.resolve(logs[2]).toFile()).start()
            processes += ffmpeg

            // ffmpeg prints a "progress=" line about twice a second; use it as a tick to re-read the playlist.
            launch(Dispatchers.IO) {
                try {
                    ffmpeg.inputStream.bufferedReader().forEachLine { line ->
                        if (line.startsWith("progress=")) {
                            HlsPlaylist.read(dir)?.let { onUpdate(PipelineUpdate.Progress(it.segments, it.seconds)) }
                        }
                    }
                } catch (_: IOException) {
                    // Stream closed because the process was killed.
                }
            }

            // Fail fast: the first process that exits non-zero cancels the rest (killed in `finally`).
            processes.zip(logs).map { (process, logFile) ->
                async {
                    val exit = process.onExit().await().exitValue()
                    if (exit != 0) {
                        val stderr = tail(dir.resolve(logFile))
                        log.warn("{} failed (exit {}):\n{}", logFile.removeSuffix(".log"), exit, stderr)
                        throw PipelineException(JobError("download_failed", lastLine(stderr) ?: "Download failed"))
                    }
                }
            }.awaitAll()
        } finally {
            processes.forEach { it.killTree() }
        }

        val stats = HlsPlaylist.read(dir)
        val expected = info.duration
        if (stats == null || !stats.ended || stats.segments == 0 ||
            (expected != null && stats.seconds < expected * 0.98 - 2)
        ) {
            throw PipelineException(JobError("download_failed", "Download ended early (${stats?.seconds ?: 0.0}s of ${expected}s)"))
        }
        (fifos + logs + INFO_FILE).forEach { Files.deleteIfExists(dir.resolve(it)) }
        onUpdate(PipelineUpdate.Progress(stats.segments, stats.seconds))
    }

    private suspend fun makeFifos(dir: Path, names: List<String>) {
        val process = ProcessBuilder(listOf("mkfifo") + names).directory(dir.toFile()).inheritIO().start()
        if (process.onExit().await().exitValue() != 0) {
            throw PipelineException(JobError("internal", "mkfifo failed"))
        }
    }

    private fun tail(file: Path, lines: Int = 20): String = try {
        Files.readAllLines(file).takeLast(lines).joinToString("\n")
    } catch (_: IOException) {
        ""
    }

    private class Info(val duration: Double?, val video: RawFormat, val audio: RawFormat, val title: String?, val channel: String?)

    @Serializable
    private class RawInfo(
        val duration: Double? = null,
        val title: String? = null,
        val channel: String? = null,
        val uploader: String? = null,
        @SerialName("is_live") val isLive: Boolean? = null,
        @SerialName("live_status") val liveStatus: String? = null,
        @SerialName("requested_formats") val requestedFormats: List<RawFormat>? = null,
    )

    @Serializable
    private class RawFormat(@SerialName("format_id") val formatId: String, val height: Int? = null)

    private companion object {
        const val INFO_FILE = "info.json"
    }
}

private fun Process.killTree() {
    descendants().forEach { it.destroyForcibly() }
    destroyForcibly()
}

private fun lastLine(text: String): String? =
    text.lineSequence().map { it.trim() }.lastOrNull { it.isNotEmpty() }?.removePrefix("ERROR: ")?.take(300)

/** Maps yt-dlp's stderr to an API error code. */
fun classifyYtDlpError(stderr: String): JobError {
    val text = stderr.lowercase().replace('’', '\'')
    val code = when {
        "not a bot" in text -> "bot_check"
        "confirm your age" in text || "age-restricted" in text || "age restricted" in text -> "age_restricted"
        "live event" in text || "premieres in" in text || "is live" in text -> "live_unsupported"
        "requested format is not available" in text -> "no_compatible_format"
        "unavailable" in text || "private video" in text || "has been removed" in text ||
            "members-only" in text || "is not available" in text -> "unavailable"
        else -> "extract_failed"
    }
    return JobError(code, lastLine(stderr) ?: "yt-dlp failed")
}
