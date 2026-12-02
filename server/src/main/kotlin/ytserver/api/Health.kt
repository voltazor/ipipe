package ytserver.api

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.future.await
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import ytserver.Config
import java.net.URI
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.time.Duration
import java.util.concurrent.TimeUnit

@Serializable
data class ToolStatus(val ytDlpVersion: String?, val ffmpegVersion: String?, val potProviderOk: Boolean)

fun interface HealthProbe {
    suspend fun check(): ToolStatus
}

class SystemHealthProbe(private val config: Config) : HealthProbe {
    private val http = HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(2)).build()

    // Tool versions cannot change without a new image, so look them up once.
    private val ytDlpVersion by lazy { firstLine(config.ytDlpBin, "--version") }
    private val ffmpegVersion by lazy { firstLine(config.ffmpegBin, "-version")?.removePrefix("ffmpeg version ")?.substringBefore(' ') }

    override suspend fun check(): ToolStatus {
        val (ytDlp, ffmpeg) = withContext(Dispatchers.IO) { ytDlpVersion to ffmpegVersion }
        return ToolStatus(ytDlp, ffmpeg, potProviderOk())
    }

    private suspend fun potProviderOk(): Boolean = try {
        val request = HttpRequest.newBuilder(URI("${config.potUrl}/ping")).timeout(Duration.ofSeconds(2)).build()
        http.sendAsync(request, HttpResponse.BodyHandlers.discarding()).await().statusCode() == 200
    } catch (_: Exception) {
        false
    }

    private fun firstLine(vararg command: String): String? = try {
        val process = ProcessBuilder(*command).redirectErrorStream(true).start()
        val line = process.inputStream.bufferedReader().use { it.readLine() }
        process.waitFor(5, TimeUnit.SECONDS)
        line?.trim()
    } catch (_: Exception) {
        null
    }
}
