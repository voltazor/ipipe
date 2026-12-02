package ytserver.cache

import kotlinx.serialization.json.Json
import org.slf4j.LoggerFactory
import ytserver.jobs.JobState
import ytserver.jobs.VideoJob
import ytserver.media.HlsPlaylist
import java.io.IOException
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardCopyOption
import kotlin.io.path.isDirectory
import kotlin.io.path.isRegularFile
import kotlin.io.path.listDirectoryEntries
import kotlin.io.path.name

/** On-disk layout: `<root>/<videoId>/{meta.json, index.m3u8, init.mp4, seg_*.m4s}`. */
class CacheStore(private val root: Path) {
    private val log = LoggerFactory.getLogger(CacheStore::class.java)
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }

    init {
        Files.createDirectories(root)
    }

    fun dir(videoId: String): Path = root.resolve(videoId)

    /** Empty directory for a new job. */
    fun prepareDir(videoId: String): Path {
        delete(videoId)
        return Files.createDirectories(dir(videoId))
    }

    fun delete(videoId: String) {
        if (!dir(videoId).toFile().deleteRecursively()) log.warn("could not fully delete cache entry {}", videoId)
    }

    fun sizeOf(videoId: String): Long = try {
        dir(videoId).listDirectoryEntries().sumOf { if (it.isRegularFile()) Files.size(it) else 0L }
    } catch (_: IOException) {
        0L // Files come and go while ffmpeg is writing; the next tick corrects it.
    }

    /** `meta.json` exists only for finished videos, which is how [loadAll] tells them from leftovers. */
    fun writeMeta(job: VideoJob) {
        val target = dir(job.videoId).resolve(META_FILE)
        val tmp = dir(job.videoId).resolve("$META_FILE.tmp")
        Files.writeString(tmp, json.encodeToString(VideoJob.serializer(), job))
        Files.move(tmp, target, StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
    }

    fun readPlaylist(videoId: String): ByteArray? = try {
        Files.readAllBytes(dir(videoId).resolve(HlsPlaylist.FILE_NAME))
    } catch (_: IOException) {
        null
    }

    /** The init segment followed by all media segments in playback order; concatenated they form one fragmented MP4. */
    fun mediaFiles(videoId: String): List<Path> {
        val entries = dir(videoId).listDirectoryEntries()
        val init = entries.filter { it.name == "init.mp4" }
        val segments = entries.filter { SEGMENT.matches(it.name) }.sortedBy { SEGMENT.find(it.name)!!.groupValues[1].toLong() }
        return if (init.isEmpty() || segments.isEmpty()) emptyList() else init + segments
    }

    /** Returns finished videos and deletes everything else (downloads interrupted by a restart). */
    fun loadAll(): List<VideoJob> = root.listDirectoryEntries().mapNotNull { entry ->
        val job = if (entry.isDirectory()) readMeta(entry) else null
        if (job == null) {
            log.info("removing incomplete cache entry {}", entry.name)
            entry.toFile().deleteRecursively()
        }
        job
    }

    private fun readMeta(entry: Path): VideoJob? = try {
        json.decodeFromString(VideoJob.serializer(), Files.readString(entry.resolve(META_FILE)))
            .takeIf { it.videoId == entry.name && it.state == JobState.READY && entry.resolve(HlsPlaylist.FILE_NAME).isRegularFile() }
    } catch (_: Exception) {
        null
    }

    private companion object {
        const val META_FILE = "meta.json"
        val SEGMENT = Regex("^seg_(\\d+)\\.m4s$")
    }
}
