package ytserver.jobs

import kotlinx.serialization.KSerializer
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.descriptors.PrimitiveKind
import kotlinx.serialization.descriptors.PrimitiveSerialDescriptor
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import java.time.Instant

@Serializable
enum class JobState {
    @SerialName("queued") QUEUED,
    @SerialName("downloading") DOWNLOADING,
    @SerialName("ready") READY,
    @SerialName("failed") FAILED,
}

@Serializable
data class JobError(val code: String, val message: String)

/** Wire format of a job (docs/api.md) and the content of `meta.json` in the cache. */
@Serializable
data class VideoJob(
    val videoId: String,
    val state: JobState,
    val playable: Boolean = false,
    val progress: Double = 0.0,
    val durationSeconds: Double? = null,
    val availableSeconds: Double = 0.0,
    val sizeBytes: Long = 0,
    val height: Int? = null,
    val title: String? = null,
    val channelTitle: String? = null,
    val playlistUrl: String = "/v1/videos/$videoId/hls/index.m3u8",
    val error: JobError? = null,
    @Serializable(InstantSerializer::class) val createdAt: Instant,
    @Serializable(InstantSerializer::class) val lastAccessedAt: Instant,
)

object InstantSerializer : KSerializer<Instant> {
    override val descriptor = PrimitiveSerialDescriptor("Instant", PrimitiveKind.STRING)
    override fun serialize(encoder: Encoder, value: Instant) = encoder.encodeString(value.toString())
    override fun deserialize(decoder: Decoder): Instant = Instant.parse(decoder.decodeString())
}
