package com.deskremote.core

import kotlinx.serialization.KSerializer
import kotlinx.serialization.json.JsonObject
import okhttp3.HttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import java.util.concurrent.TimeUnit

internal val JsonMedia = "application/json; charset=utf-8".toMediaType()
internal val OctetMedia = "application/octet-stream".toMediaType()

/**
 * Default client: generous read/write timeouts for slow mobile links, and the desktop clients' certificate pin for
 * the default server ([BootstrapPin]); all other servers use normal system validation.
 */
fun defaultHttpClient(): OkHttpClient = BootstrapPin.apply(
    OkHttpClient.Builder()
        .connectTimeout(15, TimeUnit.SECONDS)
        .readTimeout(60, TimeUnit.SECONDS)
        .writeTimeout(120, TimeUnit.SECONDS)
        .retryOnConnectionFailure(true),
).build()

/** Thin JSON-over-HTTP helper shared by the account and controller clients. */
internal class HttpCore(
    val baseUrl: HttpUrl,
    val client: OkHttpClient,
    private val userAgent: String,
    private val defaultHeaders: () -> Map<String, String>,
) {
    fun url(path: String): HttpUrl {
        val relative = path.trimStart('/')
        return baseUrl.resolve(relative) ?: throw IllegalArgumentException("bad path $path")
    }

    fun request(method: String, path: String, body: RequestBody? = null, headers: Map<String, String> = emptyMap()): Request {
        val builder = Request.Builder().url(url(path)).header("User-Agent", userAgent).header("Accept", "application/json")
        defaultHeaders().forEach { (k, v) -> builder.header(k, v) }
        headers.forEach { (k, v) -> builder.header(k, v) }
        val effectiveBody = body ?: if (method == "POST" || method == "PUT" || method == "PATCH") {
            "".toRequestBody(null)
        } else null
        return builder.method(method, effectiveBody).build()
    }

    fun <B> jsonBody(serializer: KSerializer<B>, value: B): RequestBody =
        DeskJson.encodeToString(serializer, value).toRequestBody(JsonMedia)

    /**
     * Executes and decodes a JSON response, or throws [DeskApiException] for non-2xx statuses.
     * [callTimeoutMs] bounds the whole call (DNS, connect, write, read): unlike the per-operation socket timeouts it
     * also cancels a call stuck in a blocking read, which keeps time-critical calls (lease renewal) from hanging.
     */
    fun <T> execute(request: Request, serializer: KSerializer<T>, callTimeoutMs: Long? = null): T {
        val call = client.newCall(request)
        if (callTimeoutMs != null) call.timeout().timeout(callTimeoutMs, TimeUnit.MILLISECONDS)
        return call.execute().use { response ->
            val text = response.body?.string().orEmpty()
            if (!response.isSuccessful) throw errorFrom(response.code, text)
            DeskJson.decodeFromString(serializer, text.ifBlank { "{}" })
        }
    }

    /** Executes and returns the raw response (caller closes it). Non-2xx statuses throw [DeskApiException]. */
    fun executeRaw(request: Request, accept: (Int) -> Boolean = { it in 200..299 }): Response {
        val response = client.newCall(request).execute()
        if (!accept(response.code)) {
            val text = response.use { it.body?.string().orEmpty() }
            throw errorFrom(response.code, text)
        }
        return response
    }

    companion object {
        fun errorFrom(status: Int, text: String): DeskApiException {
            val obj = runCatching { DeskJson.parseToJsonElement(text) as? JsonObject }.getOrNull()
            val parsed = obj?.let { runCatching { DeskJson.decodeFromJsonElement(ErrorBody.serializer(), it) }.getOrNull() }
            val code = parsed?.code ?: when (status) {
                401 -> "UNAUTHORIZED"
                404 -> "NOT_FOUND"
                429 -> "RATE_LIMITED"
                else -> "HTTP_$status"
            }
            // A blank message gets a readable fallback by status from DeskApiException.describe.
            val message = parsed?.message.orEmpty()
            return DeskApiException(status, code, message, obj)
        }
    }
}
