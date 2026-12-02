package ytserver

import java.nio.file.Path
import kotlin.time.Duration
import kotlin.time.Duration.Companion.minutes

data class Config(
    val apiToken: String,
    val cacheDir: Path,
    val cacheMaxBytes: Long = 20L * 1024 * 1024 * 1024,
    val maxHeight: Int = 1080,
    val maxConcurrentJobs: Int = 2,
    val potUrl: String = "http://pot-provider:4416",
    val port: Int = 8080,
    val ytDlpBin: String = "yt-dlp",
    val ffmpegBin: String = "ffmpeg",
    /** Entries accessed more recently than this are never evicted. */
    val evictionProtectWindow: Duration = 10.minutes,
) {
    companion object {
        fun fromEnv(env: Map<String, String> = System.getenv()): Config {
            fun value(name: String) = env[name]?.trim()?.takeIf { it.isNotEmpty() }
            val token = value("API_TOKEN")
            require(token != null && token != "change-me") { "API_TOKEN must be set to a secret value" }
            val defaults = Config(apiToken = token, cacheDir = Path.of(value("CACHE_DIR") ?: "/data/cache"))
            return defaults.copy(
                cacheMaxBytes = value("CACHE_MAX_BYTES")?.toLong() ?: defaults.cacheMaxBytes,
                maxHeight = value("MAX_HEIGHT")?.toInt() ?: defaults.maxHeight,
                maxConcurrentJobs = value("MAX_CONCURRENT_JOBS")?.toInt() ?: defaults.maxConcurrentJobs,
                potUrl = value("POT_URL") ?: defaults.potUrl,
                port = value("PORT")?.toInt() ?: defaults.port,
                ytDlpBin = value("YTDLP_BIN") ?: defaults.ytDlpBin,
                ffmpegBin = value("FFMPEG_BIN") ?: defaults.ffmpegBin,
            )
        }
    }
}
