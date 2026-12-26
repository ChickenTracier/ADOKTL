@file:OptIn(kotlinx.cinterop.ExperimentalForeignApi::class, androidx.compose.ui.ExperimentalComposeUiApi::class)

package com.adoktl.ios

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.Button
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.toComposeImageBitmap
import androidx.compose.ui.viewinterop.UIKitView
import androidx.compose.ui.window.ComposeUIViewController
import com.adoktl.audio.HitsoundType
import com.adoktl.audio.PcmMixer
import com.adoktl.level.LevelParser
import com.adoktl.play.LevelLoadCoordinator
import com.adoktl.play.LevelPlayer
import com.adoktl.play.PlayState
import com.adoktl.play.TimelineOverview
import com.adoktl.play.resolvePlaybackElapsed
import com.adoktl.render.gfx.*
import com.adoktl.render.scene.SceneRenderer
import com.adoktl.resources.IosPackIO
import com.adoktl.resources.ResourcePackManager
import com.adoktl.resources.StreamingTarExtractor
import com.adoktl.ui.ADOKTLApp
import com.adoktl.ui.FilePickResult
import com.adoktl.ui.GameControls
import com.adoktl.ui.LevelEntry
import com.adoktl.ui.TimelinePanel
import com.adoktl.ui.i18n.LocalStrings
import com.adoktl.util.IosHttp
import kotlinx.cinterop.addressOf
import kotlinx.cinterop.usePinned
import kotlin.io.encoding.Base64
import kotlin.io.encoding.ExperimentalEncodingApi
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.isActive
import kotlinx.coroutines.withContext
import org.jetbrains.skia.Image
import platform.Foundation.NSData
import platform.Foundation.create
import platform.posix.memcpy
import platform.UIKit.UIView
import platform.UIKit.UIViewController

interface FrameLoop {
    val playing: Boolean
    fun tick(timestamp: Double)
    fun frame(width: Int, height: Int)
    fun tap()
    fun suspendPlayback()
}

interface SongTrack {
    fun play(elapsed: Double): Double
    fun halt()
    fun clock(): Double
    fun setHitsEnabled(enabled: Boolean)
}

interface IosHost : MetalDriver {
    fun makeTrack(song: NSData?, hits: NSData?, hitRate: Int, speed: Double, gain: Double,
                  musicDelay: Double, hitOrigin: Double): SongTrack?
    fun rasterizeDecoration(text: String): NSData?
    fun surface(): UIView
    fun animate(loop: FrameLoop?)
    fun redraw()
    fun pickLevel(receiver: LevelReceiver, folderOnly: Boolean)
    fun openLocalLevels(receiver: LevelReceiver)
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
    fun readSong(filename: String, title: String): NSData?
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
            fun open(folderOnly: Boolean, local: Boolean = false) {
                if (busy.value) return
                busy.value = true
                message.value = null
                val receiver = LevelReceiver(selected, folders, { text, working ->
                    busy.value = working
                    message.value = text
                }, strings.stageReadingFile, strings.errorFailedOpenFile, strings.levelsFoundCount(0))
                if (local) host.openLocalLevels(receiver) else host.pickLevel(receiver, folderOnly)
            }
            Button(onClick = { open(true) }, enabled = !busy.value) {
                Text(strings.browseFolder)
            }
            Button(onClick = { open(true, local = true) }, enabled = !busy.value) {
                Text(strings.browseFolder + " · ADOKTL")
            }
            Button(onClick = { open(false) }, enabled = !busy.value) {
                Text(strings.selectAdofaiFile + " (.adofai / ZIP)")
            }
            message.value?.let { Text(it) }
        },
        gameViewFactory = { json, directory, _, _, controls ->
            val session = remember(json, directory, controls) { Session(host, json, controls) }
            Column(Modifier.fillMaxSize()) {
                UIKitView(factory = { host.surface() }, modifier = Modifier.fillMaxWidth().weight(1f))
                if (controls.showTimeline && !controls.isFullscreen) session.Timeline()
            }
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

private data class TimelinePosition(
    val time: Double,
    val tile: Int,
    val state: PlayState,
    val manual: Boolean
)

private class Session(private val host: IosHost, json: String, private val controls: GameControls) : FrameLoop {
    private val device = MetalDevice(host)
    private val renderer = SceneRenderer(device)
    private val player = LevelPlayer(LevelParser.parse(json))
    private var lastTick = 0.0
    private var renderDelta = 0.0
    private var track: SongTrack? = null
    private var clockStart: Long? = null
    private var audioStart = 0L
    private var scrubbing = false
    private var overview by mutableStateOf<TimelineOverview?>(null)
    private var timelinePosition by mutableStateOf(TimelinePosition(0.0, 0, PlayState.IDLE, false))
    private var timelineCollapsed by mutableStateOf(true)
    private var lastTimelineUpdate = 0.0
    override val playing: Boolean get() = !scrubbing && player.state == PlayState.PLAYING

    init {
        controls.togglePause = {
            scrubbing = false
            when (player.state) {
                PlayState.PLAYING -> player.pause()
                PlayState.PAUSED -> player.resume()
                PlayState.IDLE -> player.start(manual = player.manualMode, fromTime = player.elapsed)
                else -> player.start(manual = player.manualMode)
            }
            resetClock()
        }
        controls.restart = {
            scrubbing = false
            player.start(manual = player.manualMode)
            resetClock()
        }
        controls.seekTo = ::seek
        controls.stepTile = { delta ->
            val chart = player.chart
            if (chart.count > 0) {
                val tile = (player.currentTile + delta).coerceIn(0, chart.count - 1)
                seek(chart.tileStartTimes[tile], dragging = false)
            }
        }
        controls.setManual = {
            player.manualMode = it
            updateTimelinePosition()
        }
    }

    @Composable
    fun Timeline() {
        val chart = overview ?: return
        val position = timelinePosition
        DisposableEffect(this) {
            onDispose {
                if (scrubbing) {
                    scrubbing = false
                    resetClock()
                }
            }
        }
        TimelinePanel(
            overview = chart,
            waveformPeaks = remember { FloatArray(0) },
            currentTime = position.time,
            totalDuration = chart.totalDuration,
            currentTile = position.tile,
            totalTiles = chart.tileCount,
            playState = position.state,
            manualMode = position.manual,
            onTogglePlayPause = controls.togglePause,
            onStopToPreview = ::stopToPreview,
            onStepTile = controls.stepTile,
            onSeek = controls.seekTo,
            onToggleManual = controls.setManual,
            collapsed = timelineCollapsed,
            onToggleCollapse = { timelineCollapsed = !timelineCollapsed },
            compactTransport = true
        )
    }

    suspend fun prepare(folder: ChartFolder?) {
        renderer.setAssets(loadAssets(device, host, folder, player.requiredImages, player.requiredTexts))
        renderer.warmUpFilters(player.filterTimeline.usedFilterNames)
        val level = player.level
        val settings = level.settings
        val (musicDelay, hitOrigin) = LevelLoadCoordinator.computeSyncTiming(level, player.chart)
        val (audio, chart) = withContext(Dispatchers.Default) {
            val song = folder?.readSong(settings.songFilename.trim(), settings.song.trim())
            val hits = synthesizeLevelHits()
            host.makeTrack(song, hits, PcmMixer.SAMPLE_RATE_INT, settings.pitch / 100.0,
                settings.volume / 100.0, musicDelay, hitOrigin) to player.timelineOverview
        }
        track = audio
        player.start()
        updateTimelinePosition()
        overview = chart
    }

    private suspend fun synthesizeLevelHits(): NSData? {
        val context = currentCoroutineContext()
        val events = player.hitEventsForSynthesis().filter { it.time.isFinite() && it.time >= 0.0 &&
            it.volume.isFinite() && it.volume > 0.0 && it.type != "None" }
        if (events.isEmpty()) return null
        val sounds = mutableMapOf<String, ByteArray>()
        val keys = mutableMapOf<String, String>()
        for (type in LevelLoadCoordinator.collectNeededHitsoundTypes(events)) {
            if (!context.isActive) return null
            val key = if (type.startsWith("snd")) type else HitsoundType.fromString(type).key
            if (key.isEmpty() || '/' in key || '\\' in key) continue
            val pcm = sounds.getOrPut(key) {
                ResourcePackManager.openAssetBytes("sounds/$key.wav")?.let { PcmMixer.decodeWavPcmOrNull(it) }
                    ?: ByteArray(0)
            }
            if (pcm.isNotEmpty()) keys[type] = key
        }
        val resolved = events.mapNotNull { hit -> keys[hit.type]?.let { hit.copy(type = it) } }
        val duration = resolved.lastOrNull()?.time ?: return null
        val pcm = PcmMixer.synthesizeHitsoundTrack(resolved, sounds, duration, isCancelled = { !context.isActive })
            ?: return null
        return pcm.usePinned { NSData.create(bytes = it.addressOf(0), length = pcm.size.toULong()) }
    }

    private fun resetClock() {
        if (clockStart != null) track?.halt()
        clockStart = null
        lastTick = 0.0
        renderDelta = 0.0
        updateTimelinePosition()
        host.redraw()
    }

    private fun updateTimelinePosition() {
        timelinePosition = TimelinePosition(player.timeInLevel, player.currentTile, player.state, player.manualMode)
    }

    private fun seek(time: Double, dragging: Boolean) {
        if (!time.isFinite()) return
        scrubbing = dragging
        if (player.state == PlayState.FINISHED || player.state == PlayState.DEAD) player.stop()
        player.seekToLevelTime(time.coerceIn(0.0, player.chart.totalDuration().coerceAtLeast(0.0)))
        resetClock()
    }

    private fun stopToPreview() {
        player.stop()
        seek(0.0, dragging = false)
    }

    override fun suspendPlayback() {
        scrubbing = false
        if (player.state == PlayState.PLAYING) player.pause()
        resetClock()
    }

    private fun advance(dt: Double, timestamp: Double) {
        val now = (timestamp * 1_000_000_000).toLong()
        track?.setHitsEnabled(controls.appSettings.hitsoundEnabled)
        val start = clockStart ?: run {
            val elapsed = player.elapsed
            val anchor = track?.play(elapsed)?.takeIf { it >= 0.0 } ?: timestamp
            audioStart = (anchor * 1_000_000_000).toLong()
            (audioStart - (elapsed * 1_000_000_000).toLong()).also { clockStart = it }
        }
        if (now < audioStart) return
        val hardware = track?.clock()?.takeIf { it >= 0.0 }
        val synced = resolvePlaybackElapsed(now, start, audioStart, player.elapsed, hardware, hardware != null)
        clockStart = synced.updatedStartNanos
        player.update(dt, synced.elapsed)
        if (player.state != PlayState.PLAYING) resetClock()
    }

    override fun tap() {
        if (player.manualMode) {
            player.press()
            if (!playing) resetClock()
            else updateTimelinePosition()
        } else controls.togglePause()
    }

    override fun tick(timestamp: Double) {
        val dt = if (lastTick == 0.0) 0.0 else (timestamp - lastTick).coerceIn(0.0, 0.1)
        lastTick = timestamp
        renderDelta = (renderDelta + dt).coerceAtMost(0.1)
        if (playing) advance(dt, timestamp)
        if (controls.showTimeline && !controls.isFullscreen && timestamp - lastTimelineUpdate >= 1.0 / 15.0) {
            updateTimelinePosition()
            lastTimelineUpdate = timestamp
        }
    }

    override fun frame(width: Int, height: Int) {
        if (width <= 0 || height <= 0) return
        val snapshot = player.snapshot(renderDelta, viewportAspect = width.toDouble() / height)
        renderDelta = 0.0
        renderer.beginFrame(width, height, snapshot.background)
        renderer.render(snapshot)
        renderer.endFrame()
    }

    fun close() {
        scrubbing = false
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

@OptIn(ExperimentalEncodingApi::class)
private suspend fun loadAssets(
    device: GfxDevice,
    host: IosHost,
    folder: ChartFolder?,
    images: List<String>,
    texts: List<String>
): SceneAssets {
    fun upload(pixels: IntArray, desc: GfxTextureDesc): GfxTexture {
        val rgba = ByteArray(pixels.size * 4)
        pixels.forEachIndexed { i, argb ->
            rgba[i * 4] = (argb ushr 16).toByte()
            rgba[i * 4 + 1] = (argb ushr 8).toByte()
            rgba[i * 4 + 2] = argb.toByte()
            rgba[i * 4 + 3] = (argb ushr 24).toByte()
        }
        return device.createTexture(desc, rgba)
    }

    fun flipRows(pixels: IntArray, width: Int, height: Int) {
        for (y in 0 until height / 2) {
            val top = y * width
            val bottom = (height - 1 - y) * width
            for (x in 0 until width) {
                val first = pixels[top + x]
                pixels[top + x] = pixels[bottom + x]
                pixels[bottom + x] = first
            }
        }
    }

    fun decode(bytes: ByteArray, repeat: Boolean, flipY: Boolean = true, linear: Boolean = true): GfxTexture {
        val image = Image.makeFromEncoded(bytes).toComposeImageBitmap()
        val pixels = IntArray(image.width * image.height)
        image.readPixels(pixels)
        // The shared scene shaders use bottom-origin UVs. Edge strips are authored top-down.
        if (flipY) flipRows(pixels, image.width, image.height)
        // GLES uploads regular RGBA8 for chart and built-in art, so do not apply sRGB decoding.
        val desc = GfxTextureDesc(image.width, image.height, GfxTextureFormat.RGBA8,
            clampToEdge = !repeat, linearFilter = linear)
        return upload(pixels, desc)
    }

    fun png(path: String, repeat: Boolean = false): GfxTexture? {
        val bytes = ResourcePackManager.openAssetBytes("assets/$path") ?: return null
        return decode(bytes, repeat)
    }

    fun icons(path: String, outline: Boolean): GfxTexture? {
        val bytes = ResourcePackManager.openAssetBytes("assets/tile/$path") ?: return null
        val image = Image.makeFromEncoded(bytes).toComposeImageBitmap()
        val pixels = IntArray(image.width * image.height)
        image.readPixels(pixels)
        val side = image.width * TileIcons.columns
        val grid = TileIcons.pack(pixels, image.width, outline)
        return upload(grid, GfxTextureDesc(side, side, GfxTextureFormat.RGBA8))
    }

    val planets = buildMap<Int, GfxTexture> {
        png("planets/planet_blue.png")?.let { put(1, it) }
        val bytes = ResourcePackManager.openAssetBytes("assets/planets/planet_red.png") ?: return@buildMap
        val image = Image.makeFromEncoded(bytes).toComposeImageBitmap()
        val red = IntArray(image.width * image.height)
        image.readPixels(red)
        flipRows(red, image.width, image.height)
        val desc = GfxTextureDesc(image.width, image.height, GfxTextureFormat.RGBA8)
        put(0, upload(red, desc))

        // The GLES assets derive white and multi-planet sprites from the red sprite's shading.
        val colors = intArrayOf(0xFFFFFF, 0x4DB300, 0xFFCC00, 0xB31AFF, 0xFF1AB3, 0xFF661A, 0x1ACCE6)
        val detail = IntArray(red.size) { ((red[it] ushr 8) and 255) + (red[it] and 255) }
        val peak = detail.max().coerceAtLeast(2).toFloat()
        for ((index, color) in colors.withIndex()) {
            val tinted = IntArray(red.size) { pixel ->
                val shade = detail[pixel] / peak
                val r = ((color ushr 16) * shade).toInt()
                val g = (((color ushr 8) and 255) * shade).toInt()
                val b = ((color and 255) * shade).toInt()
                (red[pixel] and 0xFF000000.toInt()) or (r shl 16) or (g shl 8) or b
            }
            put(if (index == 0) -1 else index + 1, upload(tinted, desc))
        }
    }
    fun embedded(path: String): Map<String, GfxTexture> {
        val json = ResourcePackManager.openAssetBytes("assets/$path")?.decodeToString() ?: return emptyMap()
        val pattern = Regex("""(?:"([^"]+)"\s*:\s*)?"data:image/png;base64,([^"]+)"""")
        return buildMap {
            for (match in pattern.findAll(json)) {
                val key = match.groupValues[1]
                val texture = runCatching {
                    decode(Base64.Default.decode(match.groupValues[2]), false,
                        flipY = key.isEmpty(), linear = key != "basic")
                }.getOrNull()
                if (texture != null) put(key, texture)
            }
        }
    }

    fun defaultBackground(): GfxTexture {
        val size = 48
        val pixels = IntArray(size * size) { index ->
            val x = index % size
            val y = index / size
            val edge = minOf(x, y, size - 1 - x, size - 1 - y)
            when (edge) {
                0 -> 0x12FFFFFF
                1 -> 0x08FFFFFF
                else -> 0
            }
        }
        return upload(pixels, GfxTextureDesc(size, size, GfxTextureFormat.RGBA8,
            clampToEdge = false, linearFilter = false))
    }

    fun NSData.toByteArray() = ByteArray(length.toInt()).also { result ->
        if (result.isNotEmpty()) result.usePinned { memcpy(it.addressOf(0), bytes, length) }
    }

    return SceneAssets(
        holdTexture = embedded("hold/hold_texture.json")[""],
        trackEdgeTextures = embedded("tile/track-edge.json"),
        tileTexture = png("tile/tile_cracks.png", true) ?: png("texture.png", true),
        perlinTexture = png("tile/perlin.png", true),
        gemTexture = png("tile/gem_floorMesh.png"),
        floorGlowTexture = png("tile/floor-top-glow.png"),
        iconAtlas = icons("tile_icons.png", false),
        iconAtlasCols = TileIcons.columns,
        iconAtlasRows = TileIcons.columns,
        iconSize = 0.52f,
        iconOutlineAtlas = icons("tile_icon_outlines.png", true),
        defaultBgTileTexture = defaultBackground(),
        decorationTextures = images.map { path ->
            val bytes = withContext(Dispatchers.Default) {
                folder?.readAsset(path)?.toByteArray()
            }
            bytes?.let { runCatching { decode(it, false) }.getOrNull() }
        },
        decorationTextTextures = texts.map { text ->
            host.rasterizeDecoration(text)?.let { decode(it.toByteArray(), false) }
        },
        planetTextures = planets
    )
}
