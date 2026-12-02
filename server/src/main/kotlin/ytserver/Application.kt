package ytserver

import io.ktor.server.engine.embeddedServer
import io.ktor.server.netty.Netty
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import ytserver.api.SystemHealthProbe
import ytserver.api.module
import ytserver.cache.CacheStore
import ytserver.jobs.JobManager
import ytserver.media.YtDlpPipeline
import kotlin.time.Duration.Companion.minutes

fun main() {
    val config = Config.fromEnv()
    val store = CacheStore(config.cacheDir)
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    val jobs = JobManager(config, YtDlpPipeline(config), store, scope)
    jobs.loadFromDisk()
    scope.launch {
        while (true) {
            jobs.evict()
            delay(10.minutes)
        }
    }
    embeddedServer(Netty, port = config.port, host = "0.0.0.0") {
        module(config, jobs, store, SystemHealthProbe(config))
    }.start(wait = true)
}
