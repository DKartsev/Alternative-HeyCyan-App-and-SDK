package com.fersaiyan.cyanbridge.shared.platform

internal enum class IosQuestionKind { VOICE, IMAGE }

/** Never select a second provider when the key is missing or iOS has locked the vault. */
internal object IosAssistantSetupGate {
    fun blockingIssue(kind: IosQuestionKind): String? {
        if (IosRemoteModelSettings.officialKey.isNotBlank()) return null
        return if (platformLanguageTag().startsWith("ru"))
            "Добавьте ключ OpenAI в настройках CyanBridge Lite."
        else "Add your OpenAI key in CyanBridge Lite settings."
    }

    suspend fun announceIfBlocked(kind: IosQuestionKind, source: String): Boolean {
        val cue = blockingIssue(kind) ?: return false
        PlatformLogger.i("AssistantSetup", "Missing OpenAI key ($source, $kind)")
        IosRecordingGuard.usePlaybackRoute()
        try { IosChatPlatform.speak(cue) } finally { IosRecordingGuard.releaseAudio() }
        return true
    }

    fun showIfBlocked(kind: IosQuestionKind, launch: (suspend () -> Unit) -> Unit): Boolean {
        if (blockingIssue(kind) == null) return false
        launch { LiteOpenAI.settings() }
        return true
    }
}
