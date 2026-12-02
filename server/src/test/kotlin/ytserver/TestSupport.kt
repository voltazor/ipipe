package ytserver

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeout
import ytserver.jobs.JobError
import ytserver.media.Pipeline
import ytserver.media.PipelineException
import ytserver.media.PipelineUpdate
import java.nio.file.Files
import java.nio.file.Path
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger
import kotlin.time.Duration.Companion.seconds

/**
 * Writes two segments, reports them, then waits until the test calls [finish] or [fail].
 * Each segment file is [segmentBytes] long.
 */
class FakePipeline(private val segmentBytes: Int = 1000) : Pipeline {
    private val gates = ConcurrentHashMap<String, CompletableDeferred<JobError?>>()
    private val running = AtomicInteger()
    val maxRunning = AtomicInteger()
    val runs = AtomicInteger()

    private fun gate(videoId: String) = gates.computeIfAbsent(videoId) { CompletableDeferred() }

    fun finish(videoId: String) = gate(videoId).complete(null)

    fun fail(videoId: String, code: String) = gate(videoId).complete(JobError(code, "fake failure"))

    override suspend fun run(videoId: String, dir: Path, onUpdate: (PipelineUpdate) -> Unit) {
        runs.incrementAndGet()
        maxRunning.accumulateAndGet(running.incrementAndGet(), ::maxOf)
        try {
            onUpdate(PipelineUpdate.Info(durationSeconds = 18.0, height = 1080, title = "Fake video", channelTitle = "Fake channel"))
            Files.write(dir.resolve("init.mp4"), ByteArray(10))
            Files.write(dir.resolve("seg_00000.m4s"), ByteArray(segmentBytes))
            Files.write(dir.resolve("seg_00001.m4s"), ByteArray(segmentBytes))
            Files.writeString(dir.resolve("index.m3u8"), GROWING_PLAYLIST)
            onUpdate(PipelineUpdate.Progress(segments = 2, seconds = 12.0))

            val error = gate(videoId).await()
            gates.remove(videoId)
            if (error != null) throw PipelineException(error)

            Files.write(dir.resolve("seg_00002.m4s"), ByteArray(segmentBytes))
            Files.writeString(dir.resolve("index.m3u8"), FINISHED_PLAYLIST)
            onUpdate(PipelineUpdate.Progress(segments = 3, seconds = 18.0))
        } finally {
            running.decrementAndGet()
        }
    }

    companion object {
        val GROWING_PLAYLIST = """
            #EXTM3U
            #EXT-X-VERSION:7
            #EXT-X-TARGETDURATION:6
            #EXT-X-PLAYLIST-TYPE:EVENT
            #EXT-X-MAP:URI="init.mp4"
            #EXTINF:6.000000,
            seg_00000.m4s
            #EXTINF:6.000000,
            seg_00001.m4s
        """.trimIndent() + "\n"

        val FINISHED_PLAYLIST = GROWING_PLAYLIST + "#EXTINF:6.000000,\nseg_00002.m4s\n#EXT-X-ENDLIST\n"
    }
}

/** Polls until [condition] returns a non-null value. */
suspend fun <T : Any> eventually(condition: () -> T?): T = withTimeout(5.seconds) {
    while (true) {
        condition()?.let { return@withTimeout it }
        delay(10)
    }
    @Suppress("UNREACHABLE_CODE")
    error("unreachable")
}
