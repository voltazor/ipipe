package ytserver.api

import io.ktor.http.ContentType
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.serialization.kotlinx.json.json
import io.ktor.server.application.Application
import io.ktor.server.application.ApplicationCall
import io.ktor.server.application.install
import io.ktor.server.auth.Authentication
import io.ktor.server.auth.UserIdPrincipal
import io.ktor.server.auth.authenticate
import io.ktor.server.auth.bearer
import io.ktor.server.http.content.LocalFileContent
import io.ktor.server.plugins.contentnegotiation.ContentNegotiation
import io.ktor.server.plugins.partialcontent.PartialContent
import io.ktor.server.plugins.statuspages.StatusPages
import io.ktor.server.response.header
import io.ktor.server.response.respond
import io.ktor.server.response.respondBytes
import io.ktor.server.response.respondOutputStream
import io.ktor.server.routing.delete
import io.ktor.server.routing.get
import io.ktor.server.routing.post
import io.ktor.server.routing.route
import io.ktor.server.routing.routing
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import org.slf4j.LoggerFactory
import ytserver.Config
import ytserver.cache.CacheStore
import ytserver.jobs.JobError
import ytserver.jobs.JobManager
import ytserver.jobs.JobState
import ytserver.jobs.VideoJob
import ytserver.media.HlsPlaylist
import java.nio.file.Files
import java.security.MessageDigest
import kotlin.io.path.isRegularFile

@Serializable
data class ErrorBody(val error: JobError)

@Serializable
data class CacheUsage(val usedBytes: Long, val maxBytes: Long)

@Serializable
data class VideoList(val videos: List<VideoJob>, val usedBytes: Long, val maxBytes: Long)

@Serializable
data class HealthBody(
    val status: String,
    val ytDlpVersion: String?,
    val ffmpegVersion: String?,
    val potProviderOk: Boolean,
    val cache: CacheUsage,
)

class ApiException(val status: HttpStatusCode, val code: String, message: String) : Exception(message)

private val VIDEO_ID = Regex("^[A-Za-z0-9_-]{11}$")
private val MEDIA_FILE = Regex("^(init\\.mp4|seg_\\d{5,}\\.m4s)$")
private val PLAYLIST_TYPE = ContentType.parse("application/vnd.apple.mpegurl")
private val SEGMENT_TYPE = ContentType.parse("video/iso.segment")

fun Application.module(config: Config, jobs: JobManager, store: CacheStore, health: HealthProbe) {
    val log = LoggerFactory.getLogger("ytserver.api")
    val token = config.apiToken.toByteArray()

    install(ContentNegotiation) { json(Json { encodeDefaults = true }) }
    install(PartialContent)
    install(StatusPages) {
        exception<ApiException> { call, e ->
            call.respond(e.status, ErrorBody(JobError(e.code, e.message ?: "")))
        }
        exception<Throwable> { call, e ->
            log.error("unhandled error", e)
            call.respond(HttpStatusCode.InternalServerError, ErrorBody(JobError("internal", "Internal server error")))
        }
        status(HttpStatusCode.Unauthorized) { call, status ->
            call.respond(status, ErrorBody(JobError("unauthorized", "Missing or invalid bearer token")))
        }
        status(HttpStatusCode.NotFound) { call, status ->
            call.respond(status, ErrorBody(JobError("not_found", "No such route")))
        }
    }
    install(Authentication) {
        bearer("token") {
            authenticate { credential ->
                UserIdPrincipal("owner").takeIf { MessageDigest.isEqual(credential.token.toByteArray(), token) }
            }
        }
    }

    routing {
        authenticate("token") {
            route("/v1") {
                get("/health") {
                    val tools = health.check()
                    val ok = tools.ytDlpVersion != null && tools.ffmpegVersion != null && tools.potProviderOk
                    call.respond(
                        HealthBody(
                            status = if (ok) "ok" else "degraded",
                            ytDlpVersion = tools.ytDlpVersion,
                            ffmpegVersion = tools.ffmpegVersion,
                            potProviderOk = tools.potProviderOk,
                            cache = CacheUsage(jobs.usedBytes(), config.cacheMaxBytes),
                        ),
                    )
                }

                get("/videos") {
                    call.respond(VideoList(jobs.list(), jobs.usedBytes(), config.cacheMaxBytes))
                }

                route("/videos/{videoId}") {
                    post("/prepare") {
                        val job = jobs.prepare(call.videoId())
                        call.respond(if (job.state == JobState.READY) HttpStatusCode.OK else HttpStatusCode.Accepted, job)
                    }

                    get {
                        call.respond(jobs.get(call.videoId()) ?: throw unknownVideo())
                    }

                    delete {
                        if (!jobs.delete(call.videoId())) throw unknownVideo()
                        call.respond(HttpStatusCode.NoContent)
                    }

                    get("/hls/index.m3u8") {
                        val videoId = call.videoId()
                        val job = jobs.get(videoId) ?: throw unknownVideo()
                        val playlist = store.readPlaylist(videoId).takeIf { job.playable }
                            ?: throw ApiException(HttpStatusCode.Conflict, "not_playable", "Video is ${job.state.name.lowercase()}, not playable yet")
                        jobs.touch(videoId)
                        val text = playlist.decodeToString()
                        log.info("DIAG playlist {} segments={} ended={} ua={}", videoId, text.split("#EXTINF").size - 1, text.contains("#EXT-X-ENDLIST"), call.request.headers["User-Agent"]?.take(30))
                        call.response.header(HttpHeaders.CacheControl, "no-store")
                        call.respondBytes(HlsPlaylist.startAtBeginning(playlist.decodeToString()).toByteArray(), PLAYLIST_TYPE)
                    }

                    // The whole video as one MP4 file, for saving on the phone.
                    get("/download") {
                        val videoId = call.videoId()
                        val job = jobs.get(videoId) ?: throw unknownVideo()
                        val files = store.mediaFiles(videoId).takeIf { job.state == JobState.READY && it.isNotEmpty() }
                            ?: throw ApiException(HttpStatusCode.Conflict, "not_ready", "Video is ${job.state.name.lowercase()}, not fully downloaded yet")
                        jobs.touch(videoId)
                        call.response.header(HttpHeaders.ContentDisposition, "attachment; filename=\"$videoId.mp4\"")
                        call.respondOutputStream(ContentType.Video.MP4, contentLength = files.sumOf { Files.size(it) }) {
                            files.forEach { Files.copy(it, this) }
                        }
                    }

                    get("/hls/{file}") {
                        val videoId = call.videoId()
                        val name = call.parameters["file"].orEmpty()
                        if (!MEDIA_FILE.matches(name)) throw ApiException(HttpStatusCode.NotFound, "not_found", "No such file")
                        val file = store.dir(videoId).resolve(name)
                        if (jobs.get(videoId) == null || !file.isRegularFile()) {
                            throw ApiException(HttpStatusCode.NotFound, "not_found", "No such file")
                        }
                        jobs.touch(videoId)
                        log.info("DIAG file {} {} range={}", videoId, name, call.request.headers["Range"])
                        val type = if (name.endsWith(".mp4")) ContentType.Video.MP4 else SEGMENT_TYPE
                        call.response.header(HttpHeaders.CacheControl, "private, max-age=3600")
                        call.respond(LocalFileContent(file.toFile(), type))
                    }
                }
            }
        }
    }
}

private fun ApplicationCall.videoId(): String =
    parameters["videoId"]?.takeIf { VIDEO_ID.matches(it) }
        ?: throw ApiException(HttpStatusCode.BadRequest, "invalid_video_id", "Video ID must be 11 characters of A-Z a-z 0-9 _ -")

private fun unknownVideo() = ApiException(HttpStatusCode.NotFound, "not_found", "Unknown video")
