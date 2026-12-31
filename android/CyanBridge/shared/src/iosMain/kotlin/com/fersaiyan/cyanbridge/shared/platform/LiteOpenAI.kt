package com.fersaiyan.cyanbridge.shared.platform

import platform.Foundation.NSData
import kotlinx.coroutines.*

interface LiteHost {
    fun present(command: String)
    fun frame(jpeg: NSData?)
    fun reserve(model: String, size: Int, image: Boolean): String?
    fun settle(ticket: String, body: String?)
}

/** Only one AI photo can be in flight. Drain a late notification even after the UI closes. */
object LiteOpenAI {
    var host: LiteHost? = null
    internal var shutter: (suspend () -> Boolean)? = null
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private var waiting: CompletableDeferred<NSData>? = null
    private var discardUntil = 0L
    fun capture() {
        if (waiting != null || platformCurrentTimeMillis() < discardUntil) {
            host?.frame(null)
            return
        }
        val shot = CompletableDeferred<NSData>()
        waiting = shot
        scope.launch {
            val result = runCatching {
                withTimeoutOrNull(12000) {
                    if (shutter?.invoke() == true) shot.await() else null
                }
            }.getOrNull()
            if (waiting === shot) {
                waiting = null
                if (result == null) discardUntil = platformCurrentTimeMillis() + 3000
                host?.frame(result)
            }
        }
    }
    fun cancelCapture() {
        if (waiting != null) {
            discardUntil = platformCurrentTimeMillis() + 15000
            waiting?.cancel()
            waiting = null
        }
    }
    internal fun receive(data: NSData): Boolean {
        val shot = waiting
        if (shot != null) { shot.complete(data); return true }
        return platformCurrentTimeMillis() < discardUntil
    }
    internal fun settings() { host?.present("settings") }
    internal fun command(text: String): Boolean {
        val phrase = text.lowercase().replace('ё','е').trim().trimEnd('!', '?', '.')
        val action = when (phrase) {
            "включи зрение" -> "vision"
            "выключи зрение" -> "off"
            "что я вижу", "посмотри еще раз" -> "look"
            "прочитай текст" -> "read"
            "переведи текст" -> "translate"
            else -> return false
        }
        host?.present(action) ?: return false
        return true
    }
}
