package com.deskremote.core

import okhttp3.Call
import okio.BufferedSource

/** One server-sent event: `event:` name (default `message`) and the joined `data:` lines. */
data class ServerSentEvent(val event: String, val data: String)

/**
 * Reads the controller event stream (`GET /v1/controller/events?lease=`) and hands `update` events to the caller.
 * The other event types (`session`, `ended`) are passed on raw through [onEvent]; the app learns about the session
 * lifecycle from [SessionLifecycle] and only needs the file and clipboard updates from here.
 */
class ControllerEvents(private val api: ControllerApi) {
    @Volatile private var call: Call? = null
    @Volatile private var closed = false

    /**
     * Blocks until the stream ends (server closed it, network error, [cancelled] or [cancel]). Returns normally when
     * the stream ended cleanly; transport errors and non-2xx statuses ([DeskApiException]) are thrown so the caller
     * can back off and reconnect.
     */
    fun listen(
        lease: String,
        onUpdate: (SessionUpdate) -> Unit,
        onEvent: (ServerSentEvent) -> Unit = {},
        cancelled: () -> Boolean = { false },
    ) {
        val current = api.eventsCall(lease)
        call = current
        if (closed) current.cancel()
        current.execute().use { response ->
            if (!response.isSuccessful) throw HttpCore.errorFrom(response.code, response.body?.string().orEmpty())
            val source = response.body?.source() ?: return
            read(source, cancelled) { event ->
                if (event.event == "update") {
                    val update = runCatching { DeskJson.decodeFromString(SessionUpdate.serializer(), event.data) }.getOrNull()
                    if (update != null) onUpdate(update)
                } else {
                    onEvent(event)
                }
            }
        }
    }

    /** Stops [listen] from any thread (also one about to start); the blocked read fails with an IOException. */
    fun cancel() {
        closed = true
        call?.cancel()
    }

    companion object {
        /** Minimal `text/event-stream` parser (comments, `event:`, multi-line `data:`, blank-line dispatch). */
        fun read(source: BufferedSource, cancelled: () -> Boolean = { false }, onEvent: (ServerSentEvent) -> Unit) {
            var name: String? = null
            val data = StringBuilder()
            var hasData = false
            while (!cancelled()) {
                val line = source.readUtf8Line() ?: break
                when {
                    line.isEmpty() -> {
                        if (hasData) onEvent(ServerSentEvent(name ?: "message", data.toString()))
                        name = null
                        data.setLength(0)
                        hasData = false
                    }
                    line.startsWith(":") -> Unit // comment / keep-alive
                    else -> {
                        val colon = line.indexOf(':')
                        val field = if (colon < 0) line else line.substring(0, colon)
                        var value = if (colon < 0) "" else line.substring(colon + 1)
                        if (value.startsWith(" ")) value = value.substring(1)
                        when (field) {
                            "event" -> name = value
                            "data" -> {
                                if (hasData) data.append('\n')
                                data.append(value)
                                hasData = true
                            }
                            else -> Unit // id, retry: unused
                        }
                    }
                }
            }
        }
    }
}
