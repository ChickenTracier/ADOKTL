@file:OptIn(kotlinx.cinterop.ExperimentalForeignApi::class, androidx.compose.ui.ExperimentalComposeUiApi::class)

package com.adoktl.ios

import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.Button
import androidx.compose.material3.Text
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.toComposeImageBitmap
import androidx.compose.ui.viewinterop.UIKitView
import androidx.compose.ui.window.ComposeUIViewController
import com.adoktl.level.LevelParser
import com.adoktl.play.LevelLoadCoordinator
import com.adoktl.play.LevelPlayer
import com.adoktl.play.resolvePlaybackElapsed
import com.adoktl.play.PlayState
import com.adoktl.render.gfx.*
import com.adoktl.render.scene.SceneRenderer
import com.adoktl.resources.IosPackIO
import com.adoktl.resources.ResourcePackManager
import com.adoktl.resources.StreamingTarExtractor
import com.adoktl.ui.ADOKTLApp
import com.adoktl.ui.FilePickResult
import com.adoktl.ui.GameControls
import com.adoktl.ui.LevelEntry
import com.adoktl.ui.i18n.LocalStrings
import com.adoktl.util.IosHttp
import kotlinx.cinterop.addressOf
import kotlinx.cinterop.usePinned
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.jetbrains.skia.Image
import platform.Foundation.NSData
import platform.posix.memcpy
import platform.UIKit.UIView
import platform.UIKit.UIViewController

interface FrameLoop {
    fun frame(width: Int, height: Int, timestamp: Double)
    fun tap()
    fun suspendPlayback()
}

interface SongTrack {
    fun play(elapsed: Double)
    fun halt()
    fun clock(): Double
}

interface IosHost : MetalDriver {
    fun makeTrack(bytes: NSData, speed: Double, gain: Double, delay: Double): SongTrack?
    fun surface(): UIView
    fun animate(loop: FrameLoop?)
    fun pickLevel(receiver: LevelReceiver, folderOnly: Boolean)
    fun pickResource(receiver: ResourceReceiver)
    fun getText(url: String, headers: Map<String, String>): String?
    fun openPack(source: String, progress: PackProgress): PackInput?
}

class ResourceReceiver internal constructor(private val selected: (String) -> Unit) {
    fun submit(path: String) = selected(path)
}

class PackProgress internal constructor(private val report: (Long, Long) -> Boolean) {
    fun update(received: Long, total: Long): Boolean = report(received, total)
}

interface PackInput {
    fun chunk(length: Int): NSData?
    fun closeStream()
}

private fun configureResources(host: IosHost) {
    IosHttp.get = host::getText
    IosPackIO.stream = stream@{ source, progress, extract ->
        val input = host.openPack(source, PackProgress(progress)) ?: return@stream false
        val reader = object : StreamingTarExtractor.ByteReader {
            override fun readExact(dst: ByteArray, offset: Int, length: Int): Boolean {
                var copied = 0
                while (copied < length) {
                    val data = input.chunk(length - copied) ?: error("Invalid XZ stream")
                    val count = data.length.toInt()
                    if (count == 0) {
                        require(copied == 0) { "Truncated TAR entry" }
                        return false
                    }
                    require(count in 1..(length - copied))
                    dst.usePinned { memcpy(it.addressOf(offset + copied), data.bytes, data.length) }
                    copied += count
                }
                return true
            }
        }
        try {
            extract(reader)
            // Drain the decoder so a truncated XZ footer cannot publish a partial pack.
            val block = ByteArray(512)
            while (reader.readExact(block, 0, block.size)) require(block.all { it == 0.toByte() })
            true
        } finally {
            input.closeStream()
        }
    }
}

interface ChartFolder {
    fun readAsset(relativePath: String): NSData?
}

class LevelReceiver internal constructor(
    private val selected: (FilePickResult) -> Unit,
    private val folders: MutableMap<String, ChartFolder>,
    private val status: (String?, Boolean) -> Unit,
    private val reading: String,
    private val failed: String,
    private val empty: String
) {
    private val entries = mutableListOf<LevelEntry>()
    private val directories = mutableMapOf<String, ChartFolder>()
    private var invalidTitle: String? = null

    fun scanning() = status(reading, true)
    fun cancel() = status(null, false)

    // The picker calls add on a serial worker. Only finish publishes results to Compose.
    fun add(json: String, title: String, directory: String, path: String, folder: ChartFolder) {
        val text = json.removePrefix("\uFEFF")
        if (runCatching { LevelParser.parse(text) }.isFailure) {
            if (invalidTitle == null) invalidTitle = title
            return
        }
        directories[directory] = folder
        entries += LevelEntry(text, title, baseUri = directory, filePath = path)
    }

    fun finish(found: Boolean, issue: String?) {
        if (entries.isEmpty()) {
            val detail = issue ?: invalidTitle
            status(when {
                !detail.isNullOrBlank() -> "$failed · $detail"
                found -> failed
                else -> empty
            }, false)
            return
        }
        status(null, false)
        folders.putAll(directories)
        val single = entries.singleOrNull()
        if (single != null) {
            selected(FilePickResult(single.json, single.title, single.baseUri, filePath = single.filePath))
        } else {
            selected(FilePickResult("", "", levels = entries.sortedBy { it.title.lowercase() }))
        }
    }
}

fun mainController(host: IosHost): UIViewController = ComposeUIViewController {
    remember(host) { configureResources(host) }
    val folders = remember { mutableMapOf<String, ChartFolder>() }
    ADOKTLApp(
        onPickResourceFile = { selected -> host.pickResource(ResourceReceiver(selected)) },
        filePickerButton = { selected ->
            val strings = LocalStrings.current
            val busy = remember { mutableStateOf(false) }
            val message = remember { mutableStateOf<String?>(null) }
            fun open(folderOnly: Boolean) {
                if (busy.value) return
                busy.value = true
                message.value = null
                val receiver = LevelReceiver(selected, folders, { text, working ->
                    busy.value = working
                    message.value = text
                }, strings.stageReadingFile, strings.errorFailedOpenFile, strings.levelsFoundCount(0))
                host.pickLevel(receiver, folderOnly)
            }
            Button(onClick = { open(true) }, enabled = !busy.value) {
                Text(strings.browseFolder)
            }
            Button(onClick = { open(false) }, enabled = !busy.value) {
                Text(strings.selectAdofaiFile + " (.adofai / ZIP)")
            }
            message.value?.let { Text(it) }
        },
        gameViewFactory = { json, directory, _, _, controls ->
            val session = remember(json, directory, controls) { Session(host, json, controls) }
            UIKitView(factory = { host.surface() }, modifier = Modifier.fillMaxSize())
            LaunchedEffect(session) {
                session.prepare(directory?.let { folders[it] })
                host.animate(session)
            }
            DisposableEffect(session) {
                onDispose {
                    host.animate(null)
                    session.close()
                }
            }
        }
    )
}

private class Session(private val host: IosHost, json: String, private val controls: GameControls) : FrameLoop {
    private val device = MetalDevice(host)
    private val renderer = SceneRenderer(device)
    private val player = LevelPlayer(LevelParser.parse(json))
    private var lastTime = 0.0
    private var track: SongTrack? = null
    private var clockStart: Long? = null
    private var audioStart = 0L
    private var scrubbing = false

    init {
        controls.togglePause = {
            when (player.state) {
                PlayState.PLAYING -> player.pause()
                PlayState.PAUSED -> player.resume()
                else -> player.start(manual = player.manualMode)
            }
            resetClock()
        }
        controls.restart = {
            player.start(manual = player.manualMode)
            resetClock()
        }
        controls.seekTo = { time, dragging ->
            scrubbing = dragging
            player.seekToLevelTime(time)
            resetClock()
        }
        controls.stepTile = { delta ->
            val chart = player.chart
            if (chart.count > 0) {
                val tile = (player.currentTile + delta).coerceIn(0, chart.count - 1)
                player.seekToLevelTime(chart.tileStartTimes[tile])
                resetClock()
            }
        }
        controls.setManual = { player.manualMode = it }
    }

    suspend fun prepare(folder: ChartFolder?) {
        renderer.setAssets(loadAssets(device, folder, player.requiredImages))
        val level = player.level
        val settings = level.settings
        val song = settings.songFilename.trim()
        if (folder != null && song.isNotEmpty()) {
            val data = withContext(Dispatchers.Default) { folder.readAsset(song) }
            if (data != null) {
                val delay = LevelLoadCoordinator.computeSyncTiming(level, player.chart).first
                track = host.makeTrack(data, settings.pitch / 100.0, settings.volume / 100.0, delay)
            }
        }
        player.start()
    }

    private fun resetClock() {
        track?.halt()
        clockStart = null
        lastTime = 0.0
    }

    override fun suspendPlayback() {
        if (player.state == PlayState.PLAYING) player.pause()
        resetClock()
    }

    private fun advance(dt: Double, timestamp: Double) {
        val now = (timestamp * 1_000_000_000).toLong()
        val start = clockStart ?: (now - (player.elapsed * 1_000_000_000).toLong()).also {
            audioStart = now
            track?.play(player.elapsed)
        }
        val hardware = track?.clock()?.takeIf { it >= 0.0 }
        val synced = resolvePlaybackElapsed(now, start, audioStart, player.elapsed, hardware, hardware != null)
        clockStart = synced.updatedStartNanos
        player.update(dt, synced.elapsed)
        if (player.state != PlayState.PLAYING) resetClock()
    }

    override fun tap() {
        if (player.manualMode) player.press() else controls.togglePause()
    }

    override fun frame(width: Int, height: Int, timestamp: Double) {
        if (width <= 0 || height <= 0) return
        val dt = if (lastTime == 0.0) 0.0 else (timestamp - lastTime).coerceIn(0.0, 0.1)
        lastTime = timestamp
        if (!scrubbing && player.state == PlayState.PLAYING) advance(dt, timestamp)
        val snapshot = player.snapshot(dt, viewportAspect = width.toDouble() / height)
        renderer.beginFrame(width, height, snapshot.background)
        renderer.render(snapshot)
        renderer.endFrame()
    }

    fun close() {
        resetClock()
        track = null
        controls.togglePause = {}
        controls.restart = {}
        controls.seekTo = { _, _ -> }
        controls.stepTile = {}
        controls.setManual = {}
        device.dispose()
    }
}

private suspend fun loadAssets(
    device: GfxDevice,
    folder: ChartFolder?,
    images: List<String>
): SceneAssets {
    fun decode(bytes: ByteArray, repeat: Boolean): GfxTexture {
        val image = Image.makeFromEncoded(bytes).toComposeImageBitmap()
        val pixels = IntArray(image.width * image.height)
        image.readPixels(pixels)
        val rgba = ByteArray(pixels.size * 4)
        pixels.forEachIndexed { i, argb ->
            rgba[i * 4] = (argb ushr 16).toByte()
            rgba[i * 4 + 1] = (argb ushr 8).toByte()
            rgba[i * 4 + 2] = argb.toByte()
            rgba[i * 4 + 3] = (argb ushr 24).toByte()
        }
        return device.createTexture(GfxTextureDesc(image.width, image.height, clampToEdge = !repeat), rgba)
    }

    fun png(path: String, repeat: Boolean = false): GfxTexture? {
        val bytes = ResourcePackManager.openAssetBytes("assets/$path") ?: return null
        return decode(bytes, repeat)
    }

    val planets = buildMap<Int, GfxTexture> {
        png("planets/planet_red.png")?.let { put(0, it) }
        png("planets/planet_blue.png")?.let { put(1, it) }
    }
    return SceneAssets(
        tileTexture = png("tile/tile_cracks.png", true),
        perlinTexture = png("tile/perlin.png", true),
        gemTexture = png("tile/gem_floorMesh.png"),
        floorGlowTexture = png("tile/floor-top-glow.png"),
        iconAtlas = png("tile/tile_icons.png"),
        iconOutlineAtlas = png("tile/tile_icon_outlines.png"),
        decorationTextures = images.map { path ->
            val bytes = withContext(Dispatchers.Default) {
                val data = folder?.readAsset(path) ?: return@withContext null
                val bytes = ByteArray(data.length.toInt())
                if (bytes.isNotEmpty()) bytes.usePinned { memcpy(it.addressOf(0), data.bytes, data.length) }
                bytes
            }
            bytes?.let { runCatching { decode(it, false) }.getOrNull() }
        },
        planetTextures = planets
    )
}
