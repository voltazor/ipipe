package ytserver.jobs

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.sync.withPermit
import org.slf4j.LoggerFactory
import ytserver.Config
import ytserver.cache.CacheStore
import ytserver.cache.LruEvictor
import ytserver.media.Pipeline
import ytserver.media.PipelineException
import ytserver.media.PipelineUpdate
import java.time.Duration
import java.time.Instant
import java.util.concurrent.ConcurrentHashMap

/** Owns all jobs: one per video ID, at most [Config.maxConcurrentJobs] running, the rest queued FIFO. */
class JobManager(
    private val config: Config,
    private val pipeline: Pipeline,
    private val store: CacheStore,
    private val scope: CoroutineScope,
    private val clock: () -> Instant = Instant::now,
) {
    private class Entry(@Volatile var job: VideoJob) {
        var task: Job? = null
        var metaWrittenAt: Instant = Instant.MIN
    }

    private val log = LoggerFactory.getLogger(JobManager::class.java)
    private val entries = ConcurrentHashMap<String, Entry>()
    private val permits = Semaphore(config.maxConcurrentJobs)

    /** Serialises changes to the set of entries (prepare, delete, evict). */
    private val mutex = Mutex()

    fun loadFromDisk() {
        store.loadAll().forEach { entries[it.videoId] = Entry(it) }
        log.info("loaded {} cached videos", entries.size)
    }

    fun get(videoId: String): VideoJob? = entries[videoId]?.job

    fun list(): List<VideoJob> = entries.values.map { it.job }.sortedByDescending { it.lastAccessedAt }

    fun usedBytes(): Long = entries.values.sumOf { it.job.sizeBytes }

    /** Idempotent: returns the existing job unless there is none or it failed, in which case a new one starts. */
    suspend fun prepare(videoId: String): VideoJob = mutex.withLock {
        entries[videoId]?.job?.takeIf { it.state != JobState.FAILED }?.let { return it }
        val now = clock()
        val entry = Entry(VideoJob(videoId, JobState.QUEUED, createdAt = now, lastAccessedAt = now))
        store.prepareDir(videoId)
        entries[videoId] = entry
        entry.task = scope.launch { execute(entry) }
        entry.job
    }

    /** Cancels a running job and removes its files. False if the video is unknown. */
    suspend fun delete(videoId: String): Boolean = mutex.withLock {
        val entry = entries.remove(videoId) ?: return false
        entry.task?.cancelAndJoin()
        store.delete(videoId)
        true
    }

    /** Marks the video as just used so the evictor leaves it alone. */
    fun touch(videoId: String) {
        val entry = entries[videoId] ?: return
        val now = clock()
        val job = update(entry) { it.copy(lastAccessedAt = now) }
        if (job.state == JobState.READY && Duration.between(entry.metaWrittenAt, now) > META_WRITE_INTERVAL) {
            persist(entry, job, now)
        }
    }

    suspend fun evict() = mutex.withLock {
        val victims = LruEvictor.select(entries.values.map { it.job }, config.cacheMaxBytes, clock(), config.evictionProtectWindow)
        for (videoId in victims) {
            log.info("evicting {}", videoId)
            entries.remove(videoId)
            store.delete(videoId)
        }
    }

    private suspend fun execute(entry: Entry) {
        val videoId = entry.job.videoId
        try {
            permits.withPermit {
                update(entry) { it.copy(state = JobState.DOWNLOADING) }
                log.info("starting {}", videoId)
                pipeline.run(videoId, store.dir(videoId)) { apply(entry, it) }
                // Write meta.json before exposing READY, so a video reported as ready always survives a restart.
                val size = store.sizeOf(videoId)
                fun finished(job: VideoJob) = job.copy(state = JobState.READY, playable = true, progress = 1.0, sizeBytes = size)
                persist(entry, finished(entry.job), clock())
                val done = update(entry, ::finished)
                log.info("ready {} ({} bytes)", videoId, done.sizeBytes)
            }
            evict()
        } catch (e: CancellationException) {
            throw e
        } catch (e: PipelineException) {
            fail(entry, e.error)
        } catch (e: Exception) {
            log.error("job {} crashed", videoId, e)
            fail(entry, JobError("internal", e.message ?: e.javaClass.simpleName))
        }
    }

    private fun apply(entry: Entry, update: PipelineUpdate) {
        when (update) {
            is PipelineUpdate.Info -> update(entry) { 
                it.copy(durationSeconds = update.durationSeconds, height = update.height, title = update.title, channelTitle = update.channelTitle)
            }
            is PipelineUpdate.Progress -> {
                val size = store.sizeOf(entry.job.videoId)
                update(entry) {
                    val duration = it.durationSeconds
                    it.copy(
                        availableSeconds = update.seconds,
                        playable = it.playable || update.segments >= MIN_PLAYABLE_SEGMENTS,
                        // 1.0 is reserved for the READY state.
                        progress = if (duration != null && duration > 0) (update.seconds / duration).coerceIn(0.0, 0.99) else 0.0,
                        sizeBytes = size,
                    )
                }
            }
        }
    }

    private fun fail(entry: Entry, error: JobError) {
        log.warn("failed {}: {} {}", entry.job.videoId, error.code, error.message)
        store.delete(entry.job.videoId)
        update(entry) { it.copy(state = JobState.FAILED, playable = false, sizeBytes = 0, availableSeconds = 0.0, error = error) }
    }

    private fun persist(entry: Entry, job: VideoJob, now: Instant) {
        try {
            store.writeMeta(job)
            entry.metaWrittenAt = now
        } catch (e: java.io.IOException) {
            // Entry was deleted or evicted in the meantime.
            log.debug("could not write meta for {}", job.videoId, e)
        }
    }

    private fun update(entry: Entry, change: (VideoJob) -> VideoJob): VideoJob = synchronized(entry) {
        change(entry.job).also { entry.job = it }
    }

    private companion object {
        const val MIN_PLAYABLE_SEGMENTS = 2
        val META_WRITE_INTERVAL: Duration = Duration.ofMinutes(1)
    }
}
