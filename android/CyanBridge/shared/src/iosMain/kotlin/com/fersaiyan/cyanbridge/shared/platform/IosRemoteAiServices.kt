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
import kotlin.io.encoding.ExperimentalEncodingApi
import com.fersaiyan.cyanbridge.shared.generated.resources.*
import org.jetbrains.compose.resources.getString

/**
 * Remote OpenAI-compatible server behind the "Local" AI provider (Android:
 * RemoteOpenAiPrefs): Ollama, LM Studio, llama.cpp server, vLLM, OpenRouter...
 * The API key lives in the Keychain. When enabled it takes priority over
 * on-device models, matching Android's remote toggle.
 */
object IosRemoteModelSettings {
    private const val KEYCHAIN_API_KEY = "remote_openai_api_key"

    private val defaults get() = platform.Foundation.NSUserDefaults.standardUserDefaults
    val instructions get() = defaults.stringForKey("oa.prompt").orEmpty().trim()
    val officialKey get() = IosSecurityRegistry.bridge?.keychainGet("oa.key")?.toKotlinBytes()?.decodeToString().orEmpty()

    val model: String get() = defaults.stringForKey("oa.chat") ?: "gpt-4.1-mini"
    // Provider selection is independent of Keychain availability. Never fall back to another service.
    val isActive get() = model.isNotBlank()
    fun savedDraft() = RemoteInferenceUiState(modelName = model)
}

/** Minimal OpenAI chat-completions client (Android: RemoteOpenAiClient). */
internal object IosRemoteOpenAiClient {
    private val httpClient = PlatformHttpClient()

    /** Returns a user-facing problem with the URL/key pair, or null when it is usable. */
    suspend fun validate(baseUrl: String, apiKey: String): String? {
        val clean = baseUrl.trim().trimEnd('/')
        if (clean.isEmpty()) return getString(Res.string.i18n_ios_models_remote_url_missing)
        val scheme = clean.substringBefore("://", "").lowercase()
        if (scheme != "http" && scheme != "https") return getString(Res.string.i18n_ios_models_remote_url_scheme)
        val host = clean.substringAfter("://").substringBefore('/').substringBefore(':')
        if (host.isBlank()) return getString(Res.string.i18n_ios_models_remote_url_host)
        if ('?' in clean || '#' in clean) return getString(Res.string.i18n_ios_models_remote_url_query)
        if (apiKey.isNotBlank() && scheme == "http" && !isPrivateHost(host)) {
            return getString(Res.string.i18n_ios_models_remote_plain_http)
        }
        return null
    }

    suspend fun healthCheck(baseUrl: String, apiKey: String): String {
        validate(baseUrl, apiKey)?.let { return it }
        return runCatching {
            val response = httpClient.get(OpenAiCompatible.modelsUrl(baseUrl), authHeaders(apiKey))
            OpenAiCompatible.healthSummary(response.statusCode, response.body)
        }.getOrElse { getString(Res.string.i18n_ios_models_remote_unreachable, it.message.toString()) }
    }

    /** Same request and reply handling as Android's RemoteOpenAiClient (see [OpenAiCompatible]). */
    @OptIn(ExperimentalEncodingApi::class)
    suspend fun chat(messages: List<ChatMessage>, image: ByteArray? = null, imageMimeType: String = "image/jpeg"): String {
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
            return OpenAiCompatible.parseChatCompletion(response.body)
        } finally {
            budget.settle(ticket, body)
        }
    }

    private fun authHeaders(apiKey: String): Map<String, String> =
        if (apiKey.isBlank()) emptyMap() else mapOf("Authorization" to "Bearer ${apiKey.trim()}")

    private fun isPrivateHost(host: String): Boolean {
        val h = host.lowercase()
        if (h == "localhost" || h.endsWith(".local") || !h.contains('.')) return true
        val octets = h.split('.').mapNotNull { it.toIntOrNull() }
        if (octets.size != 4) return false
        return octets[0] == 10 || octets[0] == 127 ||
            (octets[0] == 192 && octets[1] == 168) ||
            (octets[0] == 172 && octets[1] in 16..31) ||
            (octets[0] == 100 && octets[1] in 64..127)
    }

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
private suspend fun noLocalModel(): String = getString(Res.string.i18n_ios_models_no_local_model)

/**
 * Routing order (Android 2.6.0: GlassesAssistantRoutingPolicy + AiProviderRouter): Pro (Settings ▸ AI provider is Pro
 * and this iPhone is signed in to an active Pro account) goes straight to the relay with the account token and the
 * chosen Pro model; otherwise the Local provider: a remote server, else the on-device model, else a setup error
 * ([LocalModelUnavailableException]). Without Pro nothing goes to the free relay (it serves Gemini Live only).
 */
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
internal object IosProRelay {
    private val transport: HttpTransport = IosHttpTransport
    private val client = RelayClient(IosRelaySettings, transport)

    /**
     * A Pro chat turn; [onDelta] gets the reply as it streams in (Android 2.6.0 VoiceQuestionFlow), so the glasses start
     * speaking with the first sentence. A stream that broke off keeps the text that already arrived.
     */
    suspend fun chat(messages: List<ChatMessage>, model: String?, onDelta: ((String) -> Unit)? = null): String =
        client.chat(
            chatId = null,
            prompt = messages.lastOrNull { it.role.equals("user", ignoreCase = true) }?.content.orEmpty(),
            messages = messages.map { mapOf("role" to it.role, "content" to it.content) },
            modelOverride = model ?: IosProSettingsStore.requestsModel,
            onDelta = onDelta,
        ).getOrElse {
            val partial = (it as? com.fersaiyan.cyanbridge.shared.ai.RelayStreamException)?.partialText.orEmpty()
            if (partial.isNotBlank()) return partial.also { _ -> PlatformLogger.w("IosProRelay", "Pro chat stream failed after ${partial.length} chars: ${it.message}") }
            PlatformLogger.e("IosProRelay", "Pro chat failed", it)
            freeCloudLimitReply(it)?.let { sentence -> return sentence }
            "Error: ${it.message ?: "Pro relay failed"}"
        }

    /** A new chat's title with the Pro Requests model; failures stay failures (never "Error: …" text). */
    suspend fun title(prompt: String): Result<String> = client.chat(
        chatId = null,
        prompt = prompt,
        messages = listOf(mapOf("role" to "user", "content" to prompt)),
        modelOverride = IosProSettingsStore.requestsModel,
    )

    suspend fun analyzeImage(imageData: ByteArray, prompt: String, mimeType: String, onDelta: ((String) -> Unit)? = null): String {
        val filename = if (mimeType.equals("image/png", ignoreCase = true)) "image.png" else "image.jpg"
        return client.imageQuery(
            image = RelayMedia(filename) { imageData },
            prompt = prompt,
            // Free cloud: null = the relay's default (cheap router), never the Pro choice.
            modelOverride = if (IosFreeCloud.isActive) null else IosProSettingsStore.imageQuestionsModel,
            onDelta = onDelta,
        ).getOrElse {
            // A stream that failed after text arrived keeps that text (Android AssistantProviderQueries.relayText).
            val partial = (it as? com.fersaiyan.cyanbridge.shared.ai.RelayStreamException)?.partialText.orEmpty()
            if (partial.isNotBlank()) return partial.also { _ -> PlatformLogger.w("IosProRelay", "Pro image stream failed after ${partial.length} chars: ${it.message}") }
            PlatformLogger.e("IosProRelay", "Pro image question failed", it)
            freeCloudLimitReply(it)?.let { sentence -> return sentence }
            "Error: ${it.message ?: "Pro relay failed"}"
        }
    }

    /**
     * 402 free_cloud_daily_limit (2.6.1 free cloud): today's free questions are used up. The relay's sentence (in the
     * app language), else the app's in the app language, is the answer the glasses speak (Android RelayErrorLocalizer),
     * and the download/trial offer appears ([IosFreeCloud.onDailyLimit]); null for any other error.
     */
    private fun freeCloudLimitReply(error: Throwable): String? = IosFreeCloud.limitSentence(error.message)
}
