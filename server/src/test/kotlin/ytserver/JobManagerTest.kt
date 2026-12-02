package ytserver

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import ytserver.cache.CacheStore
import ytserver.jobs.JobManager
import ytserver.jobs.JobState
import ytserver.jobs.VideoJob
import java.nio.file.Files
import java.nio.file.Path
import java.time.Instant
import kotlin.io.path.exists
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.time.Duration.Companion.minutes

class JobManagerTest {
    private val root: Path = Files.createTempDirectory("ytserver-test")
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val pipeline = FakePipeline()
    private var now: Instant = Instant.parse("2026-01-01T00:00:00Z")

    private fun manager(maxBytes: Long = Long.MAX_VALUE, maxJobs: Int = 2) = JobManager(
        Config(apiToken = "t", cacheDir = root, cacheMaxBytes = maxBytes, maxConcurrentJobs = maxJobs, evictionProtectWindow = 10.minutes),
        pipeline, CacheStore(root), scope, clock = { now },
    )

    private fun JobManager.awaitState(id: String, state: JobState): VideoJob =
        runBlocking { eventually { get(id)?.takeIf { it.state == state } } }

    @AfterTest
    fun tearDown() {
        scope.cancel()
        root.toFile().deleteRecursively()
    }

    @Test
    fun `job becomes playable while downloading and ready when the pipeline finishes`(): Unit = runBlocking {
        val jobs = manager()
        assertEquals(JobState.QUEUED, jobs.prepare(A).state)

        val downloading = eventually { jobs.get(A)?.takeIf { it.playable } }
        assertEquals(JobState.DOWNLOADING, downloading.state)
        assertEquals(12.0, downloading.availableSeconds)
        assertEquals(12.0 / 18.0, downloading.progress, 1e-9)
        assertEquals(1080, downloading.height)
        assertEquals("Fake video", downloading.title)
        assertEquals("Fake channel", downloading.channelTitle)

        pipeline.finish(A)
        val ready = jobs.awaitState(A, JobState.READY)
        assertEquals(1.0, ready.progress)
        assertEquals(18.0, ready.availableSeconds)
        assertTrue(ready.sizeBytes >= 3000)
        assertTrue(root.resolve(A).resolve("meta.json").exists())
    }

    @Test
    fun `prepare is idempotent`(): Unit = runBlocking {
        val jobs = manager()
        jobs.prepare(A)
        jobs.prepare(A)
        pipeline.finish(A)
        jobs.awaitState(A, JobState.READY)
        assertEquals(JobState.READY, jobs.prepare(A).state)
        assertEquals(1, pipeline.runs.get())
    }

    @Test
    fun `failed job reports the error, keeps no files, and can be retried`(): Unit = runBlocking {
        val jobs = manager()
        jobs.prepare(A)
        pipeline.fail(A, "bot_check")
        val failed = jobs.awaitState(A, JobState.FAILED)
        assertEquals("bot_check", failed.error?.code)
        assertFalse(failed.playable)
        assertFalse(root.resolve(A).exists())

        jobs.prepare(A)
        pipeline.finish(A)
        assertNull(jobs.awaitState(A, JobState.READY).error)
        assertEquals(2, pipeline.runs.get())
    }

    @Test
    fun `jobs beyond the concurrency limit wait in the queue`(): Unit = runBlocking {
        val jobs = manager(maxJobs = 1)
        jobs.prepare(A)
        jobs.awaitState(A, JobState.DOWNLOADING)
        jobs.prepare(B)
        assertEquals(JobState.QUEUED, jobs.get(B)?.state)

        pipeline.finish(A)
        jobs.awaitState(B, JobState.DOWNLOADING)
        pipeline.finish(B)
        jobs.awaitState(B, JobState.READY)
        assertEquals(1, pipeline.maxRunning.get())
    }

    @Test
    fun `delete cancels a running job and removes its files`(): Unit = runBlocking {
        val jobs = manager(maxJobs = 1)
        jobs.prepare(A)
        jobs.awaitState(A, JobState.DOWNLOADING)
        assertTrue(jobs.delete(A))
        assertNull(jobs.get(A))
        assertFalse(root.resolve(A).exists())
        assertFalse(jobs.delete(A))

        // The permit was released, so the next job runs.
        jobs.prepare(B)
        jobs.awaitState(B, JobState.DOWNLOADING)
        Unit
    }

    @Test
    fun `restart keeps finished videos and discards interrupted downloads`(): Unit = runBlocking {
        val first = manager()
        first.prepare(A)
        first.prepare(B)
        pipeline.finish(A)
        first.awaitState(A, JobState.READY)
        eventually { first.get(B)?.takeIf { it.playable } }

        val second = manager()
        second.loadFromDisk()
        assertEquals(JobState.READY, second.get(A)?.state)
        assertEquals("Fake video", second.get(A)?.title)
        assertNull(second.get(B))
        assertFalse(root.resolve(B).exists())
    }

    @Test
    fun `least recently used videos are evicted when the cache is over its limit`(): Unit = runBlocking {
        // Each finished fake video is a little over 3000 bytes, so only two fit.
        val jobs = manager(maxBytes = 7000)
        for (id in listOf(A, B)) {
            jobs.prepare(id)
            pipeline.finish(id)
            jobs.awaitState(id, JobState.READY)
            now = now.plusSeconds(60)
        }
        now = now.plusSeconds(3600)
        jobs.touch(A) // A is now the most recently used, B the eviction candidate.
        now = now.plusSeconds(3600)

        jobs.prepare(C)
        pipeline.finish(C)
        jobs.awaitState(C, JobState.READY)

        eventually { Unit.takeIf { jobs.get(B) == null && !root.resolve(B).exists() } }
        assertNotNull(jobs.get(A))
        assertNotNull(jobs.get(C))
    }

    private companion object {
        const val A = "aaaaaaaaaaa"
        const val B = "bbbbbbbbbbb"
        const val C = "ccccccccccc"
    }
}
