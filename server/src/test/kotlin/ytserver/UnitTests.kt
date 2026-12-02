package ytserver

import ytserver.cache.LruEvictor
import ytserver.jobs.JobState
import ytserver.jobs.VideoJob
import ytserver.media.HlsPlaylist
import ytserver.media.PlaylistStats
import ytserver.media.classifyYtDlpError
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.time.Duration.Companion.minutes

class LruEvictorTest {
    private val now = Instant.parse("2026-01-01T12:00:00Z")

    private fun job(id: String, size: Long, minutesAgo: Long, state: JobState = JobState.READY) =
        VideoJob(id, state, sizeBytes = size, createdAt = now, lastAccessedAt = now.minusSeconds(minutesAgo * 60))

    private fun select(maxBytes: Long, vararg jobs: VideoJob) = LruEvictor.select(jobs.toList(), maxBytes, now, 10.minutes)

    @Test
    fun `nothing is evicted under the limit`() {
        assertEquals(emptyList(), select(300, job("a", 100, 60), job("b", 100, 30)))
    }

    @Test
    fun `oldest entries go first and only as many as needed`() {
        assertEquals(listOf("c", "a"), select(150, job("a", 100, 60), job("b", 100, 30), job("c", 100, 90)))
    }

    @Test
    fun `running and recently used entries are never evicted`() {
        val jobs = arrayOf(job("a", 100, 5), job("b", 100, 60, JobState.DOWNLOADING), job("c", 100, 60))
        assertEquals(listOf("c"), select(0, *jobs))
    }
}

class HlsPlaylistTest {
    @Test
    fun `counts segments and seconds of a growing playlist`() {
        assertEquals(PlaylistStats(segments = 2, seconds = 12.0, ended = false), HlsPlaylist.stats(FakePipeline.GROWING_PLAYLIST))
    }

    @Test
    fun `detects a finished playlist`() {
        assertEquals(PlaylistStats(segments = 3, seconds = 18.0, ended = true), HlsPlaylist.stats(FakePipeline.FINISHED_PLAYLIST))
    }
}

class YtDlpErrorTest {
    private fun code(stderr: String) = classifyYtDlpError(stderr).code

    @Test
    fun `maps known yt-dlp errors to API codes`() {
        assertEquals("bot_check", code("ERROR: [youtube] x: Sign in to confirm you’re not a bot. Use --cookies"))
        assertEquals("age_restricted", code("ERROR: [youtube] x: Sign in to confirm your age. This video may be inappropriate"))
        assertEquals("unavailable", code("ERROR: [youtube] x: Video unavailable. This video is private"))
        assertEquals("unavailable", code("ERROR: [youtube] x: This video is unavailable"))
        assertEquals("no_compatible_format", code("ERROR: [youtube] x: Requested format is not available. Use --list-formats"))
        assertEquals("live_unsupported", code("ERROR: [youtube] x: This live event will begin in 3 hours."))
        assertEquals("extract_failed", code("ERROR: something new"))
    }

    @Test
    fun `message is the last error line without the prefix`() {
        assertEquals("second", classifyYtDlpError("WARNING: first\nERROR: second\n").message)
    }
}
