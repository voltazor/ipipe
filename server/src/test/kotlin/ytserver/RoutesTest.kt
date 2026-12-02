package ytserver

import io.ktor.client.HttpClient
import io.ktor.client.request.bearerAuth
import io.ktor.client.request.delete
import io.ktor.client.request.get
import io.ktor.client.request.header
import io.ktor.client.request.post
import io.ktor.client.statement.HttpResponse
import io.ktor.client.statement.bodyAsText
import io.ktor.client.statement.readRawBytes
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.server.testing.ApplicationTestBuilder
import io.ktor.server.testing.testApplication
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import ytserver.api.HealthProbe
import ytserver.api.ToolStatus
import ytserver.api.module
import ytserver.cache.CacheStore
import ytserver.jobs.JobManager
import java.nio.file.Files
import java.nio.file.Path
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertContains
import kotlin.test.assertEquals

class RoutesTest {
    private val root: Path = Files.createTempDirectory("ytserver-routes")
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val pipeline = FakePipeline()
    private val config = Config(apiToken = TOKEN, cacheDir = root, cacheMaxBytes = 1_000_000)

    @AfterTest
    fun tearDown() {
        scope.cancel()
        root.toFile().deleteRecursively()
    }

    private fun api(test: suspend ApplicationTestBuilder.(HttpClient) -> Unit) = testApplication {
        val store = CacheStore(root)
        val jobs = JobManager(config, pipeline, store, scope)
        application { module(config, jobs, store, HealthProbe { ToolStatus("2026.10.26", "6.1.1", potProviderOk = true) }) }
        test(client)
    }

    private suspend fun HttpClient.authGet(path: String) = get(path) { bearerAuth(TOKEN) }

    private suspend fun HttpResponse.json(): JsonObject = Json.parseToJsonElement(bodyAsText()).jsonObject

    private suspend fun HttpResponse.errorCode() = json()["error"]!!.jsonObject["code"]!!.jsonPrimitive.content

    private suspend fun HttpClient.awaitJob(predicate: (JsonObject) -> Boolean): JsonObject {
        repeat(500) {
            val job = authGet("/v1/videos/$ID").json()
            if (predicate(job)) return job
            kotlinx.coroutines.delay(10)
        }
        error("job never reached the expected state")
    }

    @Test
    fun `requests without a valid token are rejected`() = api { client ->
        val missing = client.get("/v1/videos")
        assertEquals(HttpStatusCode.Unauthorized, missing.status)
        assertEquals("unauthorized", missing.errorCode())
        assertEquals(HttpStatusCode.Unauthorized, client.get("/v1/videos") { bearerAuth("wrong") }.status)
    }

    @Test
    fun `malformed video IDs and unknown videos are rejected`() = api { client ->
        val bad = client.post("/v1/videos/..%2Fetc/prepare") { bearerAuth(TOKEN) }
        assertEquals(HttpStatusCode.BadRequest, bad.status)
        assertEquals("invalid_video_id", bad.errorCode())
        assertEquals(HttpStatusCode.NotFound, client.authGet("/v1/videos/$ID").status)
        assertEquals(HttpStatusCode.NotFound, client.delete("/v1/videos/$ID") { bearerAuth(TOKEN) }.status)
    }

    @Test
    fun `prepare, play while downloading, finish, delete`() = api { client ->
        val created = client.post("/v1/videos/$ID/prepare") { bearerAuth(TOKEN) }
        assertEquals(HttpStatusCode.Accepted, created.status)
        val job = created.json()
        assertEquals("queued", job["state"]!!.jsonPrimitive.content)
        assertEquals("/v1/videos/$ID/hls/index.m3u8", job["playlistUrl"]!!.jsonPrimitive.content)
        assertContains(job.keys, "error")

        client.awaitJob { it["playable"]!!.jsonPrimitive.content == "true" }
        val playlist = client.authGet("/v1/videos/$ID/hls/index.m3u8")
        assertEquals(HttpStatusCode.OK, playlist.status)
        assertEquals("application/vnd.apple.mpegurl", playlist.headers[HttpHeaders.ContentType])
        assertEquals("no-store", playlist.headers[HttpHeaders.CacheControl])
        val body = playlist.bodyAsText()
        assertContains(body, "#EXTM3U\n#EXT-X-START:TIME-OFFSET=0\n")
        assertEquals(FakePipeline.GROWING_PLAYLIST, body.replace("#EXT-X-START:TIME-OFFSET=0\n", ""))

        val segment = client.authGet("/v1/videos/$ID/hls/seg_00000.m4s")
        assertEquals(HttpStatusCode.OK, segment.status)
        assertEquals("video/iso.segment", segment.headers[HttpHeaders.ContentType])
        assertEquals(1000, segment.readRawBytes().size)
        val range = client.get("/v1/videos/$ID/hls/seg_00000.m4s") {
            bearerAuth(TOKEN)
            header(HttpHeaders.Range, "bytes=0-99")
        }
        assertEquals(HttpStatusCode.PartialContent, range.status)
        assertEquals(100, range.readRawBytes().size)
        assertEquals(HttpStatusCode.OK, client.authGet("/v1/videos/$ID/hls/init.mp4").status)
        assertEquals(HttpStatusCode.NotFound, client.authGet("/v1/videos/$ID/hls/meta.json").status)
        assertEquals(HttpStatusCode.NotFound, client.authGet("/v1/videos/$ID/hls/seg_00099.m4s").status)
        val early = client.authGet("/v1/videos/$ID/download")
        assertEquals(HttpStatusCode.Conflict, early.status)
        assertEquals("not_ready", early.errorCode())

        pipeline.finish(ID)
        client.awaitJob { it["state"]!!.jsonPrimitive.content == "ready" }
        val download = client.authGet("/v1/videos/$ID/download")
        assertEquals(HttpStatusCode.OK, download.status)
        assertEquals("video/mp4", download.headers[HttpHeaders.ContentType])
        assertEquals("3010", download.headers[HttpHeaders.ContentLength])
        assertEquals(3010, download.readRawBytes().size) // init.mp4 + three segments
        assertEquals(HttpStatusCode.OK, client.post("/v1/videos/$ID/prepare") { bearerAuth(TOKEN) }.status)
        assertEquals(FakePipeline.FINISHED_PLAYLIST, client.authGet("/v1/videos/$ID/hls/index.m3u8").bodyAsText())

        val list = client.authGet("/v1/videos").json()
        assertEquals(1, list["videos"]!!.jsonArray.size)
        assertEquals("1000000", list["maxBytes"]!!.jsonPrimitive.content)

        assertEquals(HttpStatusCode.NoContent, client.delete("/v1/videos/$ID") { bearerAuth(TOKEN) }.status)
        assertEquals(HttpStatusCode.NotFound, client.authGet("/v1/videos/$ID").status)
    }

    @Test
    fun `playlist is refused until the video is playable`() = api { client ->
        client.post("/v1/videos/$ID/prepare") { bearerAuth(TOKEN) }
        pipeline.fail(ID, "unavailable")
        val failed = client.awaitJob { it["state"]!!.jsonPrimitive.content == "failed" }
        assertEquals("unavailable", failed["error"]!!.jsonObject["code"]!!.jsonPrimitive.content)
        val playlist = client.authGet("/v1/videos/$ID/hls/index.m3u8")
        assertEquals(HttpStatusCode.Conflict, playlist.status)
        assertEquals("not_playable", playlist.errorCode())
    }

    @Test
    fun `health reports tool versions and cache usage`() = api { client ->
        val health = client.authGet("/v1/health").json()
        assertEquals("ok", health["status"]!!.jsonPrimitive.content)
        assertEquals("2026.10.26", health["ytDlpVersion"]!!.jsonPrimitive.content)
        assertEquals("1000000", health["cache"]!!.jsonObject["maxBytes"]!!.jsonPrimitive.content)
    }

    private companion object {
        const val TOKEN = "secret-token"
        const val ID = "dQw4w9WgXcQ"
    }
}
