@file:OptIn(kotlinx.cinterop.ExperimentalForeignApi::class)

package com.adoktl.ios

import com.adoktl.render.gfx.*
import kotlinx.cinterop.*
import platform.Foundation.NSData
import platform.Foundation.create

// Only the host touches Metal objects. The renderer retains each handle for its Kotlin lifetime.
interface MetalDriver {
    fun upload(bytes: NSData): Any
    fun texture(width: Int, height: Int, pixels: NSData?, format: String, linear: Boolean, clamp: Boolean): Any
    fun pipeline(vertex: String, fragment: String, blend: String, layout: NSData): Any
    fun begin()
    fun pass(target: Any?, clear: Boolean, red: Float, green: Float, blue: Float, alpha: Float)
    fun copyImage(source: Any?, destination: Any?)
    fun bindTexture(image: Any, slot: Int)
    fun draw(state: Any, vertices: Any, indices: Any, instances: Any?, params: NSData, count: Int, copies: Int)
    fun finish()
}

private fun FloatArray.bytes(count: Int = size) = usePinned {
    NSData.create(bytes = it.addressOf(0), length = (count * 4).toULong())
}

private fun IntArray.bytes(count: Int = size) = usePinned {
    NSData.create(bytes = it.addressOf(0), length = (count * 4).toULong())
}

private class Buffer(override val sizeBytes: Int, var handle: Any? = null) : GfxBuffer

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

    override fun createBuffer(desc: GfxBufferDesc, floatData: FloatArray?, intData: IntArray?): GfxBuffer {
        val buffer = Buffer(desc.sizeBytes)
        if (floatData != null) updateBuffer(buffer, floatData, floatData.size)
        if (intData != null) updateIndexBuffer(buffer, intData, intData.size)
        return buffer
    }

    // A buffer can be streamed several times per frame. Keep earlier draws' allocations immutable.
    override fun updateBuffer(buffer: GfxBuffer, floatData: FloatArray, count: Int) {
        (buffer as Buffer).handle = if (count > 0) driver.upload(floatData.bytes(count)) else null
    }

    override fun updateIndexBuffer(buffer: GfxBuffer, intData: IntArray, count: Int) {
        (buffer as Buffer).handle = if (count > 0) driver.upload(intData.bytes(count)) else null
    }

    override fun createTexture(desc: GfxTextureDesc, rgbaPixels: ByteArray): GfxTexture {
        val pixels = rgbaPixels.usePinned {
            NSData.create(bytes = it.addressOf(0), length = rgbaPixels.size.toULong())
        }
        return Texture(desc, driver.texture(desc.width, desc.height, pixels, desc.format.name,
            desc.linearFilter, desc.clampToEdge))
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
        return Pipeline(desc, driver.pipeline(desc.key.name, fragment, desc.blend.name, fields.toIntArray().bytes()))
    }

    // SceneRenderer submits in painter order with depth testing disabled.
    override fun createRenderTarget(width: Int, height: Int, withDepth: Boolean, linearFilter: Boolean): GfxRenderTarget {
        val desc = GfxTextureDesc(width, height, linearFilter = linearFilter)
        return Target(Texture(desc, driver.texture(width, height, null, "target", linearFilter, true)))
    }

    override fun resizeRenderTarget(target: GfxRenderTarget, width: Int, height: Int): GfxRenderTarget {
        if (width == target.width && height == target.height) return target
        return createRenderTarget(width, height, false, (target.colorTexture as Texture).info.linearFilter)
    }

    override fun bindRenderTarget(target: GfxRenderTarget?, viewport: GfxViewport?, clear: GfxClearColor?) {
        active = target as Target?
        driver.pass(active?.colorTexture?.handle, clear != null,
            clear?.r ?: 0f, clear?.g ?: 0f, clear?.b ?: 0f, clear?.a ?: 1f)
    }

    override fun copyRenderTarget(src: GfxRenderTarget?, dst: GfxRenderTarget?) {
        driver.copyImage((src as Target?)?.colorTexture?.handle, (dst as Target?)?.colorTexture?.handle)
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
        driver.draw(pipeline.handle, checkNotNull(vertex.handle), checkNotNull(index.handle),
            instances, pipeline.params.bytes(), indexCount, instanceCount)
        stats = GfxStats(stats.drawCalls + 1, stats.triangles + indexCount / 3 * instanceCount,
            stats.instances + instanceCount)
    }

    override fun dispose() {
        textures.clear()
        active = null
        instance = null
    }
}
