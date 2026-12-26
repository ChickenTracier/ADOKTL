@file:OptIn(kotlinx.cinterop.ExperimentalForeignApi::class)

package com.adoktl.resources

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.cinterop.*
import platform.Foundation.*
import platform.posix.fclose
import platform.posix.fopen
import platform.posix.fwrite
import platform.posix.memcpy

// Platform decompression feeds the existing validated TAR reader.
object IosPackIO {
    lateinit var stream: (String, (Long, Long) -> Boolean, (StreamingTarExtractor.ByteReader) -> Unit) -> Boolean
}

actual object ResourcePackManager {
    private val bundledRoot = requireNotNull(NSBundle.mainBundle.resourcePath) + "/adoktl-resources/"
    private const val INDEX = "adoktl-resources.index"
    private const val ACTIVE = "adoktl.resourceSlot"
    private val store = NSHomeDirectory() + "/Library/Application Support/adoktl"
    private val manager = NSFileManager.defaultManager
    private val defaults = NSUserDefaults.standardUserDefaults
    private val installation = NSLock()
    private val publication = NSRecursiveLock()
    private val selected = MutableStateFlow(bundledRoot)
    private val root: String get() = selected.value
    private val bundledFiles by lazy { index(bundledRoot) }
    private val files: List<String> get() = if (root == bundledRoot) bundledFiles else index(root)

    private fun index(base: String): List<String> =
        readBytes(base + INDEX)?.decodeToString()?.lines()?.filter { it.isNotBlank() }.orEmpty()

    private fun valid(base: String) = listOf("assets/planets/planet_red.png", "assets/planets/planet_blue.png")
        .all { manager.fileExistsAtPath(base + it) }

    private val current = MutableStateFlow(ResourcePackState())
    actual val state: StateFlow<ResourcePackState> = current.asStateFlow()

    actual fun initializeIfNeeded() {
        if (!state.value.isReady) refreshState()
    }

    actual fun refreshState(): ResourcePackState {
        publication.lock()
        try {
            val slot = defaults.stringForKey(ACTIVE)?.takeIf { it == "a" || it == "b" }
            val external = slot?.let { "$store/$it/" }?.takeIf { valid(it) && manager.fileExistsAtPath(it + INDEX) }
            selected.value = external ?: bundledRoot
            return publish(external != null)
        } finally {
            publication.unlock()
        }
    }

    private fun publish(external: Boolean): ResourcePackState {
        val files = this.files
        val languages = files.filter { it.startsWith("i18n/") && it.endsWith("/strings.xml") }
            .mapNotNull { I18nLocaleFolders.folderToLanguageTag(it.split('/')[1]) }
        val bundled = bundledFiles.isNotEmpty()
        val manifest = readTextAsset("manifest.json").orEmpty()
        val version = Regex(""""version"\s*:\s*"([^"]*)"""").find(manifest)?.groupValues?.get(1).orEmpty()
        current.value = ResourcePackState(
            source = when {
                external -> ResourceSource.EXTERNAL
                bundled -> ResourceSource.BUNDLED
                else -> ResourceSource.NONE
            },
            versionTag = version,
            hasExternalOverride = external,
            hasBundledFallback = bundled,
            activeFileCount = files.size,
            availableLanguages = I18nLocaleFolders.sortLanguageTags(languages)
        )
        return current.value
    }

    actual fun openAssetBytes(relativePath: String): ByteArray? {
        if (relativePath.split('/').any { it == ".." } || relativePath.contains(0.toChar())) return null
        return readBytes(root + relativePath)
    }

    private fun readBytes(path: String): ByteArray? {
        val data = NSData.dataWithContentsOfFile(path) ?: return null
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

    actual fun installFromLocalPath(path: String): ResourcePackState =
        install(path, { false }, {})
    actual fun downloadAndInstall(
        url: String,
        isCancelled: () -> Boolean,
        onProgress: (ResourceTransferProgress) -> Unit
    ): ResourcePackState {
        require(url.startsWith("https://", ignoreCase = true))
        return install(url, isCancelled, onProgress)
    }

    private fun install(
        source: String,
        cancelled: () -> Boolean,
        progress: (ResourceTransferProgress) -> Unit
    ): ResourcePackState {
        check(installation.tryLock()) { "Resource installation in progress" }
        val slot = if (defaults.stringForKey(ACTIVE) == "a") "b" else "a"
        val destination = "$store/$slot/"
        var published = false
        try {
            if (manager.fileExistsAtPath(destination)) check(manager.removeItemAtPath(destination, null))
            check(manager.createDirectoryAtPath(destination, true, null, null))
            val sink = PackSink(destination, cancelled)
            val ok = IosPackIO.stream(source, { done, total ->
                progress(ResourceTransferProgress("downloading", done, total))
                !cancelled()
            }) { reader ->
                progress(ResourceTransferProgress("installing", 0L, -1L))
                val paths = StreamingTarExtractor.extract(reader, sink)
                require(valid(destination)) { "Invalid resource pack" }
                sink.writeIndex(paths)
            }
            check(ok && !cancelled() && valid(destination)) { "Invalid or cancelled resource pack" }
            publication.lock()
            try {
                defaults.setObject(slot, forKey = ACTIVE)
                published = true
                return refreshState()
            } finally {
                publication.unlock()
            }
        } finally {
            if (!published) manager.removeItemAtPath(destination, null)
            installation.unlock()
        }
    }

    actual fun clearExternalOverride(): ResourcePackState {
        check(installation.tryLock()) { "Resource installation in progress" }
        try {
            defaults.removeObjectForKey(ACTIVE)
            val result = refreshState()
            manager.removeItemAtPath(store, null)
            return result
        } finally {
            installation.unlock()
        }
    }
}

private class PackSink(private val root: String, private val cancelled: () -> Boolean) :
    StreamingTarExtractor.StreamSink {
    private var total = 0L
    private val seen = mutableSetOf<String>()

    override fun writeFile(
        relativePath: String,
        size: Long,
        consumePayload: (ByteArray, (Int) -> Unit) -> Unit
    ) {
        require(relativePath.none { it.isISOControl() } && relativePath.length <= 1024)
        require(seen.size < 100_000 && seen.add(relativePath.lowercase()))
        require(size in 0..(512L shl 20) && total <= (2L shl 30) - size)
        total += size
        val path = root + relativePath
        check(NSFileManager.defaultManager.createDirectoryAtPath(path.substringBeforeLast('/'), true, null, null))
        val output = checkNotNull(fopen(path, "wb"))
        try {
            val buffer = ByteArray(32 * 1024)
            consumePayload(buffer) { count ->
                check(!cancelled()) { "Cancelled" }
                buffer.usePinned {
                    check(fwrite(it.addressOf(0), 1uL, count.toULong(), output) == count.toULong())
                }
            }
        } finally {
            check(fclose(output) == 0)
        }
    }

    fun writeIndex(paths: List<String>) {
        val bytes = paths.joinToString("\n", postfix = "\n").encodeToByteArray()
        writeFile("adoktl-resources.index", bytes.size.toLong()) { buffer, emit ->
            var offset = 0
            while (offset < bytes.size) {
                val count = minOf(bytes.size - offset, buffer.size)
                bytes.copyInto(buffer, 0, offset, offset + count)
                emit(count)
                offset += count
            }
        }
    }
}
