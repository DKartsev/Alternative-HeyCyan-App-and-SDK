package com.fersaiyan.cyanbridge.shared.platform

import com.fersaiyan.cyanbridge.shared.ai.ChatAiService
import com.fersaiyan.cyanbridge.shared.ai.ChatMessage
import com.fersaiyan.cyanbridge.shared.ai.ChatResponse
import com.fersaiyan.cyanbridge.shared.ai.ImageAiService
import com.fersaiyan.cyanbridge.shared.ai.OpenAiCompatible
import com.fersaiyan.cyanbridge.shared.ai.RelayClient
import com.fersaiyan.cyanbridge.shared.ai.RelayMedia
import com.fersaiyan.cyanbridge.shared.ai.RelayTranscribeUnavailable
import com.fersaiyan.cyanbridge.shared.ai.VoiceAiService
import com.fersaiyan.cyanbridge.shared.localmodels.LocalModelUnavailableException
import com.fersaiyan.cyanbridge.shared.localmodels.RemoteInferenceUiState
import com.fersaiyan.cyanbridge.shared.prefs.AssistantPrefs.RemoteOpenAi
import kotlinx.cinterop.ExperimentalForeignApi
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull
import platform.Foundation.NSFileManager
import platform.Foundation.NSLocale
import platform.Foundation.NSTemporaryDirectory
import platform.Foundation.NSURL
import platform.Speech.SFSpeechRecognizer
import platform.Speech.SFSpeechRecognizerAuthorizationStatus
import platform.Speech.SFSpeechURLRecognitionRequest
import kotlin.coroutines.resume
import kotlin.io.encoding.Base64
import kotlinx.serialization.json.*
import com.fersaiyan.cyanbridge.shared.ai.VoiceQueryDetails
import com.fersaiyan.cyanbridge.shared.ai.VoiceQueryTelemetry
import kotlin.io.encoding.ExperimentalEncodingApi
import com.fersaiyan.cyanbridge.shared.generated.resources.*
import org.jetbrains.compose.resources.getString

object IosRemoteModelSettings {
    private val defaults get() = platform.Foundation.NSUserDefaults.standardUserDefaults
    val instructions get() = defaults.stringForKey("oa.prompt").orEmpty().trim()
    val officialKey get() = IosSecurityRegistry.bridge?.keychainGet("oa.key")?.toKotlinBytes()?.decodeToString().orEmpty()

    val model: String get() = defaults.stringForKey("oa.chat")?.takeIf { it in setOf("gpt-4.1", "gpt-4.1-mini") } ?: "gpt-4.1-mini"
    // Provider selection is independent of Keychain availability. Never fall back to another service.
    val isActive get() = model.isNotBlank()
    fun savedDraft() = RemoteInferenceUiState(modelName = model)
}

/** Minimal OpenAI chat-completions client (Android: RemoteOpenAiClient). */
internal object IosRemoteOpenAiClient {
    private val httpClient = PlatformHttpClient()

    suspend fun chat(messages: List<ChatMessage>, image: ByteArray? = null, imageMimeType: String = "image/jpeg"): String =
        detailed(messages, image, imageMimeType).reply

    @OptIn(ExperimentalEncodingApi::class)
    suspend fun detailed(messages: List<ChatMessage>, image: ByteArray? = null, imageMimeType: String = "image/jpeg"): VoiceQueryDetails {
        val started = platformElapsedRealtimeMillis()
        val baseUrl = "https://api.openai.com/v1"
        val apiKey = IosRemoteModelSettings.officialKey
        require(apiKey.isNotBlank()) { "Добавьте API-ключ в настройках OpenAI" }
        val prompt = IosRemoteModelSettings.instructions
        val payload = OpenAiCompatible.buildChatCompletionPayload(
            model = IosRemoteModelSettings.model,
            messages = (if (prompt.isEmpty()) messages else listOf(ChatMessage("system", prompt)) + messages).map { mapOf("role" to it.role, "content" to it.content) },
            maxTokens = 2048,
            temperature = 0.7,
            images = listOfNotNull(image?.let { bytes -> { OpenAiCompatible.EncodedAttachment(Base64.encode(bytes), imageMimeType) } }),
        )
        val url = OpenAiCompatible.chatCompletionsUrl(baseUrl)
        PlatformLogger.i(TAG, "chat -> $url model=${IosRemoteModelSettings.model} image=${image != null}")
        val budget = checkNotNull(LiteOpenAI.host)
        val ticket = budget.reserve(IosRemoteModelSettings.model, messages.sumOf { it.content.encodeToByteArray().size } + prompt.length, image != null)
            ?: error("Недостаточно бюджета OpenAI")
        var body: String? = null
        try {
            val response = httpClient.post(url, payload.toString(), authHeaders(apiKey) + ("Content-Type" to "application/json"))
            check(response.isSuccessful) { "OpenAI HTTP ${response.statusCode}" }
            body = response.body
            val answer = OpenAiCompatible.parseChatCompletion(response.body)
            val usage = Json.parseToJsonElement(response.body).jsonObject["usage"] as? JsonObject
            val elapsed = (platformElapsedRealtimeMillis() - started).coerceAtLeast(1)
            val input = usage?.get("prompt_tokens")?.jsonPrimitive?.intOrNull ?: 0
            val output = usage?.get("completion_tokens")?.jsonPrimitive?.intOrNull ?: 0
            return VoiceQueryDetails(answer, VoiceQueryTelemetry(input, output, input * 1000.0 / elapsed, output * 1000.0 / elapsed, elapsed))
        } finally {
            budget.settle(ticket, body)
        }
    }

    private fun authHeaders(apiKey: String): Map<String, String> =
        if (apiKey.isBlank()) emptyMap() else mapOf("Authorization" to "Bearer ${apiKey.trim()}")

    private const val TAG = "IosRemoteOpenAi"
}

/** Speech-to-text on the iPhone for recorded audio files (no relay account needed). */
@OptIn(ExperimentalForeignApi::class)
internal object IosOnDeviceTranscriber {
    /** Each request gets its own file: a question's words may be recognized while another recording is. */
    private var requests = 0

    /**
     * [onDeviceOnly]: never the server recognizer (a language without an on-device model gives ""), for words that are
     * only context (the on-device model's conversation).
     */
    suspend fun transcribe(audio: ByteArray, mimeType: String, onDeviceOnly: Boolean = false): String {
        if (audio.isEmpty() || !requestAuthorization()) return ""
        val extension = when {
            mimeType.contains("wav", ignoreCase = true) -> "wav"
            mimeType.contains("aac", ignoreCase = true) -> "aac"
            else -> "m4a"
        }
        // The app language, as the question recognizer (IosVoiceQuestion) and Android's on-device transcriber.
        val language = platformLanguageTag()
        val recognizer = SFSpeechRecognizer(locale = NSLocale(localeIdentifier = language))
        if (!recognizer.isAvailable()) return ""
        if (onDeviceOnly && !recognizer.supportsOnDeviceRecognition) return ""
        val path = "${NSTemporaryDirectory()}cyanbridge-transcribe-${++requests}.$extension"
        if (!IosMediaPlatform.writeFile(path, audio)) return ""
        val request = SFSpeechURLRecognitionRequest(uRL = NSURL.fileURLWithPath(path))
        if (recognizer.supportsOnDeviceRecognition) request.requiresOnDeviceRecognition = true
        val text = withTimeoutOrNull(120_000L) {
            suspendCancellableCoroutine { continuation ->
                val task = recognizer.recognitionTaskWithRequest(request) { result, error ->
                    if (!continuation.isActive) return@recognitionTaskWithRequest
                    when {
                        result?.isFinal() == true -> continuation.resume(result.bestTranscription.formattedString)
                        error != null -> {
                            PlatformLogger.w(TAG, "On-device transcription failed: ${error.localizedDescription}")
                            continuation.resume(result?.bestTranscription?.formattedString.orEmpty())
                        }
                    }
                }
                continuation.invokeOnCancellation { task.cancel() }
            }
        }.orEmpty()
        NSFileManager.defaultManager.removeItemAtPath(path, null)
        return text.trim()
    }

    private suspend fun requestAuthorization(): Boolean = suspendCancellableCoroutine { continuation ->
        SFSpeechRecognizer.requestAuthorization { status ->
            if (continuation.isActive) {
                continuation.resume(status == SFSpeechRecognizerAuthorizationStatus.SFSpeechRecognizerAuthorizationStatusAuthorized)
            }
        }
    }

    private const val TAG = "IosTranscriber"
}

/** Android LocalModelsProvider's message when the Local provider has no model (the chat shows it as a setup step). */
internal class IosRoutedChatAiService : ChatAiService {
    override suspend fun chat(messages: List<ChatMessage>, model: String?): ChatResponse {
        val reply = runCatching { IosRemoteOpenAiClient.chat(messages) }.getOrElse { "Error: ${it.message}" }
        return ChatResponse(ChatMessage("assistant", reply))
    }
}
internal class IosRoutedImageAiService : ImageAiService {
    override suspend fun analyzeImage(imageData: ByteArray, prompt: String, mimeType: String): String =
        runCatching { IosRemoteOpenAiClient.chat(listOf(ChatMessage("user", prompt)), imageData, mimeType) }
            .getOrElse { "Error: ${it.message}" }
}
internal class IosRoutedVoiceAiService : VoiceAiService {
    override suspend fun transcribe(audioData: ByteArray, mimeType: String): String =
        IosOnDeviceTranscriber.transcribe(audioData, mimeType)
}
