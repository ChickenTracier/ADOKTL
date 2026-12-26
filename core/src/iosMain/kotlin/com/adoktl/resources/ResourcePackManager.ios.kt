package com.adoktl.resources

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import platform.Foundation.NSBundle
import platform.Foundation.NSData
import platform.Foundation.dataWithContentsOfFile
import kotlinx.cinterop.ExperimentalForeignApi
import kotlinx.cinterop.addressOf
import kotlinx.cinterop.usePinned
import platform.posix.memcpy

actual object ResourcePackManager {
    private val root = requireNotNull(NSBundle.mainBundle.resourcePath) + "/adoktl/"
    private val files by lazy {
        readTextAsset("adoktl-resources.index")?.lineSequence()
            ?.filter { it.isNotBlank() }?.toList().orEmpty()
    }
    private val current = MutableStateFlow(ResourcePackState())
    actual val state: StateFlow<ResourcePackState> = current.asStateFlow()

    actual fun initializeIfNeeded() {
        if (!state.value.isReady) refreshState()
    }

    actual fun refreshState(): ResourcePackState {
        val languages = files.filter { it.startsWith("i18n/") && it.endsWith("/strings.xml") }
            .mapNotNull { I18nLocaleFolders.folderToLanguageTag(it.split('/')[1]) }
        val bundled = files.isNotEmpty()
        current.value = ResourcePackState(
            source = if (bundled) ResourceSource.BUNDLED else ResourceSource.NONE,
            hasBundledFallback = bundled,
            activeFileCount = files.size,
            availableLanguages = I18nLocaleFolders.sortLanguageTags(languages)
        )
        return current.value
    }

    @OptIn(ExperimentalForeignApi::class)
    actual fun openAssetBytes(relativePath: String): ByteArray? {
        if (relativePath.split('/').any { it == ".." } || relativePath.contains(0.toChar())) return null
        val data = NSData.dataWithContentsOfFile(root + relativePath) ?: return null
        val bytes = ByteArray(data.length.toInt())
        if (bytes.isNotEmpty()) bytes.usePinned { memcpy(it.addressOf(0), data.bytes, data.length) }
        return bytes
    }

    actual fun readTextAsset(relativePath: String): String? = openAssetBytes(relativePath)?.decodeToString()

    actual fun listRelativeFiles(prefix: String): List<String> {
        val dir = prefix.trim('/')
        return files.filter { dir.isEmpty() || it.startsWith("$dir/") }
    }

    actual fun loadI18nStrings(languageFolder: String): Map<String, String> =
        readTextAsset("i18n/$languageFolder/strings.xml")?.let { XmlStringsParser.parse(it) }.orEmpty()

    actual fun installFromLocalPath(path: String): ResourcePackState = error("iOS uses bundled resources")
    actual fun downloadAndInstall(
        url: String,
        isCancelled: () -> Boolean,
        onProgress: (ResourceTransferProgress) -> Unit
    ): ResourcePackState = error("iOS uses bundled resources")
    actual fun clearExternalOverride(): ResourcePackState = state.value
}
