@file:OptIn(kotlinx.cinterop.ExperimentalForeignApi::class)

package com.adoktl.ios

import com.adoktl.render.gfx.*
import kotlinx.cinterop.*
import platform.Foundation.NSData
import platform.Foundation.create

// Only the host touches Metal objects. The renderer retains each handle for its Kotlin lifetime.
interface MetalDriver {
    fun upload(bytes: NSData, dynamic: Boolean): Any
    fun texture(width: Int, height: Int, pixels: NSData?, format: String, linear: Boolean, clamp: Boolean, mipmapped: Boolean): Any
    fun pipeline(vertex: String, fragment: String, blend: String, layout: NSData): Any
    fun begin()
    fun pass(target: Any?, x: Int, y: Int, width: Int, height: Int,
             clear: Boolean, red: Float, green: Float, blue: Float, alpha: Float)
    fun blitImage(source: Any?, destination: Any?)
    fun bindTexture(image: Any, slot: Int)
    fun draw(state: Any, vertices: Any, indices: Any, instances: Any?, params: NSData, count: Int, copies: Int, cull: String)
    fun finish()
}

// The host copies or encodes the bytes before returning from the pinned scope.
private fun borrowedBytes(pointer: COpaquePointer, count: Int): NSData {
    return NSData.create(bytesNoCopy = pointer, length = (count * 4).toULong(), freeWhenDone = false)
}

private class Buffer(desc: GfxBufferDesc) : GfxBuffer {
    override val sizeBytes = desc.sizeBytes
    val dynamic = desc.usage == GfxBufferUsage.DYNAMIC
    var handle: Any? = null
}

private class Texture(val info: GfxTextureDesc, val handle: Any) : GfxTexture {
    override val width = info.width
    override val height = info.height
    override val logicalWidth = info.logicalWidth
    override val logicalHeight = info.logicalHeight
}

private class Target(override val colorTexture: Texture) : GfxRenderTarget {
    override val width = colorTexture.width
    override val height = colorTexture.height
}

private class Pipeline(override val desc: GfxPipelineDesc, val handle: Any) : GfxPipeline {
    val layout = HlslUniformLayouts.layoutFor(desc.key)
    val params = FloatArray(layout.sizeBytes / 4)

    fun put(name: String, values: FloatArray) {
        val offset = layout.offsetOf(name)
        if (offset >= 0) values.copyInto(params, offset)
    }
}

internal class MetalDevice(private val driver: MetalDriver) : GfxDevice {
    override val backend = GfxBackendType.METAL
    override val backendInfo = "Apple Metal"
    override var stats = GfxStats()
        private set

    private lateinit var pipeline: Pipeline
    private lateinit var vertex: Buffer
    private lateinit var index: Buffer
    private var instance: Buffer? = null
    private var camera = FloatArray(16)
    private val textures = mutableMapOf<Int, Texture>()
    private var active: Target? = null
    private var activeViewport = GfxViewport(0, 0, 1, 1)

    override fun createBuffer(desc: GfxBufferDesc, floatData: FloatArray?, intData: IntArray?): GfxBuffer {
        val buffer = Buffer(desc)
        if (floatData != null) updateBuffer(buffer, floatData, floatData.size)
        if (intData != null) updateIndexBuffer(buffer, intData, intData.size)
        return buffer
    }

    // A buffer can be streamed several times per frame. Keep earlier draws' allocations immutable.
    override fun updateBuffer(buffer: GfxBuffer, floatData: FloatArray, count: Int) {
        val target = buffer as Buffer
        target.handle = if (count > 0) floatData.usePinned {
            driver.upload(borrowedBytes(it.addressOf(0), count), target.dynamic)
        } else null
    }

    override fun updateIndexBuffer(buffer: GfxBuffer, intData: IntArray, count: Int) {
        val target = buffer as Buffer
        target.handle = if (count > 0) intData.usePinned {
            driver.upload(borrowedBytes(it.addressOf(0), count), target.dynamic)
        } else null
    }

    override fun createTexture(desc: GfxTextureDesc, rgbaPixels: ByteArray): GfxTexture {
        val pixels = rgbaPixels.usePinned {
            NSData.create(bytes = it.addressOf(0), length = rgbaPixels.size.toULong())
        }
        return Texture(desc, driver.texture(desc.width, desc.height, pixels, desc.format.name,
            desc.linearFilter, desc.clampToEdge, desc.generateMipmaps))
    }

    override fun createPipeline(desc: GfxPipelineDesc) = makePipeline(desc, desc.key.name)

    override fun createFilterPipeline(filterName: String, desc: GfxPipelineDesc): GfxPipeline? {
        val key = GlFilterShaders.resolveKey(filterName)
        if (key !in GlFilterShaders.ALL_FILTER_KEYS) return null
        return makePipeline(desc, "FILTER_$key")
    }

    private fun makePipeline(desc: GfxPipelineDesc, fragment: String): GfxPipeline {
        val fields = mutableListOf<Int>()
        fun append(layout: GfxVertexLayout, slot: Int) {
            for (attribute in layout.attributes) {
                fields.addAll(listOf(slot, layout.strideBytes, attribute.location,
                    attribute.components, attribute.offsetBytes))
            }
        }
        append(desc.vertexLayout, 1)
        desc.instanceLayout?.let { append(it, 2) }
        val layout = fields.toIntArray().usePinned {
            NSData.create(bytes = it.addressOf(0), length = (fields.size * 4).toULong())
        }
        return Pipeline(desc, driver.pipeline(desc.key.name, fragment, desc.blend.name, layout))
    }

    // SceneRenderer submits in painter order with depth testing disabled.
    override fun createRenderTarget(width: Int, height: Int, withDepth: Boolean, linearFilter: Boolean): GfxRenderTarget {
        val desc = GfxTextureDesc(width, height, linearFilter = linearFilter)
        return Target(Texture(desc, driver.texture(width, height, null, "target", linearFilter, true, false)))
    }

    override fun resizeRenderTarget(target: GfxRenderTarget, width: Int, height: Int): GfxRenderTarget {
        if (width == target.width && height == target.height) return target
        return createRenderTarget(width, height, false, (target.colorTexture as Texture).info.linearFilter)
    }

    override fun bindRenderTarget(target: GfxRenderTarget?, viewport: GfxViewport?, clear: GfxClearColor?) {
        active = target as Target?
        if (viewport != null) activeViewport = viewport
        val vp = activeViewport
        driver.pass(active?.colorTexture?.handle, vp.x, vp.y, vp.width, vp.height, clear != null,
            clear?.r ?: 0f, clear?.g ?: 0f, clear?.b ?: 0f, clear?.a ?: 1f)
    }

    override fun copyRenderTarget(src: GfxRenderTarget?, dst: GfxRenderTarget?) {
        driver.blitImage((src as Target?)?.colorTexture?.handle, (dst as Target?)?.colorTexture?.handle)
        bindRenderTarget(active)
    }

    override fun beginFrame(viewport: GfxViewport, clear: GfxClearColor) {
        stats = GfxStats()
        driver.begin()
        bindRenderTarget(null, viewport, clear)
    }

    override fun endFrame() = driver.finish()

    override fun setCamera(viewProjection: FloatArray) {
        viewProjection.copyInto(camera)
        if (::pipeline.isInitialized) pipeline.put("uViewProj", camera)
    }

    override fun bindPipeline(pipeline: GfxPipeline) {
        this.pipeline = pipeline as Pipeline
        this.pipeline.put("uViewProj", camera)
        textures.clear()
    }

    override fun bindVertexBuffer(buffer: GfxBuffer) { vertex = buffer as Buffer }
    override fun bindIndexBuffer(buffer: GfxBuffer) { index = buffer as Buffer }
    override fun bindInstanceBuffer(buffer: GfxBuffer) { instance = buffer as Buffer }

    override fun setUniform1f(name: String, value: Float) = pipeline.put(name, floatArrayOf(value))
    override fun setUniform2f(name: String, x: Float, y: Float) = pipeline.put(name, floatArrayOf(x, y))
    override fun setUniform3f(name: String, x: Float, y: Float, z: Float) = pipeline.put(name, floatArrayOf(x, y, z))
    override fun setUniform4f(name: String, x: Float, y: Float, z: Float, w: Float) =
        pipeline.put(name, floatArrayOf(x, y, z, w))
    override fun setUniformMat4(name: String, value: FloatArray) = pipeline.put(name, value)

    override fun setUniformTexture(name: String, texture: GfxTexture, unit: Int) {
        textures[unit] = texture as Texture
    }

    override fun drawIndexed(indexCount: Int, instanceCount: Int) {
        if (indexCount <= 0 || instanceCount <= 0) return
        for ((unit, texture) in textures) driver.bindTexture(texture.handle, unit + 1)
        val instances = if (pipeline.desc.instanceLayout != null) instance?.handle else null
        val params = pipeline.params
        params.usePinned {
            driver.draw(pipeline.handle, checkNotNull(vertex.handle), checkNotNull(index.handle),
                instances, borrowedBytes(it.addressOf(0), params.size), indexCount, instanceCount, pipeline.desc.cull.name)
        }
        stats = GfxStats(stats.drawCalls + 1, stats.triangles + indexCount / 3 * instanceCount,
            stats.instances + instanceCount)
    }

    override fun dispose() {
        textures.clear()
        active = null
        instance = null
    }
}
