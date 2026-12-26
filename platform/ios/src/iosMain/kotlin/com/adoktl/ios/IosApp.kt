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
import com.adoktl.play.LevelPlayer
import com.adoktl.play.PlayState
import com.adoktl.render.gfx.*
import com.adoktl.render.scene.SceneRenderer
import com.adoktl.resources.ResourcePackManager
import com.adoktl.ui.ADOKTLApp
import com.adoktl.ui.FilePickResult
import com.adoktl.ui.GameControls
import com.adoktl.ui.LevelEntry
import com.adoktl.ui.i18n.LocalStrings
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
}

interface IosHost : MetalDriver {
    fun surface(): UIView
    fun animate(loop: FrameLoop?)
    fun pickLevel(receiver: LevelReceiver)
}

interface ChartFolder {
    fun readAsset(relativePath: String): NSData?
}

class LevelReceiver internal constructor(
    private val selected: (FilePickResult) -> Unit,
    private val folders: MutableMap<String, ChartFolder>,
    private val report: (String) -> Unit,
    private val failed: String,
    private val empty: String
) {
    private val entries = mutableListOf<LevelEntry>()
    private val directories = mutableMapOf<String, ChartFolder>()

    // The picker calls add on its serial worker. Only finish publishes to Compose.
    fun add(json: String, title: String, directory: String, path: String, folder: ChartFolder) {
        if (runCatching { LevelParser.parse(json) }.isFailure) return
        directories[directory] = folder
        entries += LevelEntry(json, title, baseUri = directory, filePath = path)
    }

    fun finish(found: Boolean) {
        if (entries.isEmpty()) {
            report(if (found) failed else empty)
            return
        }
        folders.putAll(directories)
        selected(FilePickResult("", "", levels = entries.sortedBy { it.title.lowercase() }))
    }
}

fun mainController(host: IosHost): UIViewController = ComposeUIViewController {
    val folders = remember { mutableMapOf<String, ChartFolder>() }
    ADOKTLApp(
        filePickerButton = { selected ->
            val strings = LocalStrings.current
            val error = remember { mutableStateOf<String?>(null) }
            Button(onClick = {
                error.value = null
                host.pickLevel(LevelReceiver(selected, folders, { error.value = it },
                    strings.loadFailed, strings.levelsFoundCount(0)))
            }) {
                Text(strings.browseFolder)
            }
            error.value?.let { Text(it) }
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

private class Session(host: IosHost, json: String, private val controls: GameControls) : FrameLoop {
    private val device = MetalDevice(host)
    private val renderer = SceneRenderer(device)
    private val player = LevelPlayer(LevelParser.parse(json))
    private var lastTime = 0.0

    init {
        controls.togglePause = {
            when (player.state) {
                PlayState.PLAYING -> player.pause()
                PlayState.PAUSED -> player.resume()
                else -> player.start(manual = player.manualMode)
            }
        }
        controls.restart = { player.start(manual = player.manualMode) }
        controls.seekTo = { time, _ -> player.seekToLevelTime(time) }
        controls.stepTile = { delta ->
            val chart = player.chart
            if (chart.count > 0) {
                val tile = (player.currentTile + delta).coerceIn(0, chart.count - 1)
                player.seekToLevelTime(chart.tileStartTimes[tile])
            }
        }
        controls.setManual = { player.manualMode = it }
    }

    suspend fun prepare(folder: ChartFolder?) {
        renderer.setAssets(loadAssets(device, folder, player.requiredImages))
        player.start()
    }

    override fun tap() {
        if (player.manualMode) player.press() else controls.togglePause()
    }

    override fun frame(width: Int, height: Int, timestamp: Double) {
        if (width <= 0 || height <= 0) return
        val dt = if (lastTime == 0.0) 0.0 else (timestamp - lastTime).coerceIn(0.0, 0.1)
        lastTime = timestamp
        if (player.state == PlayState.PLAYING) player.update(dt)
        val snapshot = player.snapshot(dt, viewportAspect = width.toDouble() / height)
        renderer.beginFrame(width, height, snapshot.background)
        renderer.render(snapshot)
        renderer.endFrame()
    }

    fun close() {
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
