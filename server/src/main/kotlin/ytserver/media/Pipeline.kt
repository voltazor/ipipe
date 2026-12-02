package ytserver.media

import ytserver.jobs.JobError
import java.nio.file.Path

sealed interface PipelineUpdate {
    data class Info(
        val durationSeconds: Double?,
        val height: Int?,
        val title: String? = null,
        val channelTitle: String? = null,
    ) : PipelineUpdate

    /** What the HLS playlist currently lists. */
    data class Progress(val segments: Int, val seconds: Double) : PipelineUpdate
}

class PipelineException(val error: JobError) : Exception("${error.code}: ${error.message}")

/** Turns a video ID into an HLS playlist (`index.m3u8` + segments) inside [dir]. */
fun interface Pipeline {
    /**
     * Returns once the playlist is complete. Throws [PipelineException] on failure.
     * Cancelling the calling coroutine stops all work.
     */
    suspend fun run(videoId: String, dir: Path, onUpdate: (PipelineUpdate) -> Unit)
}
