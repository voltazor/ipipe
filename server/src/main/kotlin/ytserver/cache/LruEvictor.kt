package ytserver.cache

import ytserver.jobs.JobState
import ytserver.jobs.VideoJob
import java.time.Instant
import kotlin.time.Duration
import kotlin.time.toJavaDuration

object LruEvictor {
    /**
     * Video IDs to delete, least recently accessed first, to bring the cache under [maxBytes].
     * Only finished videos that have not been accessed within [protectWindow] are candidates,
     * so the result may leave the cache over the limit.
     */
    fun select(jobs: Collection<VideoJob>, maxBytes: Long, now: Instant, protectWindow: Duration): List<String> {
        var total = jobs.sumOf { it.sizeBytes }
        val cutoff = now.minus(protectWindow.toJavaDuration())
        return jobs.asSequence()
            .filter { it.state == JobState.READY && it.lastAccessedAt.isBefore(cutoff) }
            .sortedBy { it.lastAccessedAt }
            .takeWhile { total > maxBytes }
            .onEach { total -= it.sizeBytes }
            .map { it.videoId }
            .toList()
    }
}
