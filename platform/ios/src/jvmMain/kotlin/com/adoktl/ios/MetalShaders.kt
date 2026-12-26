package com.adoktl.ios

import com.adoktl.render.gfx.GfxPipelineKey
import com.adoktl.render.gfx.GlFilterShaders
import com.adoktl.render.gfx.VulkanFilterShaders
import com.adoktl.render.gfx.VulkanShaders
import java.io.File

// Use the GLES effect bodies with the Vulkan catalog's explicit resource bindings.
// Metal and Vulkan share a framebuffer origin and depth range. Metal clip Y points up.
fun main(args: Array<String>) {
    val output = File(args.first()).apply { mkdirs() }
    fun runTool(vararg command: String) {
        val process = ProcessBuilder(*command).directory(output).inheritIO().start()
        check(process.waitFor() == 0) { command.joinToString(" ") }
    }

    fun compile(name: String, source: String) {
        val input = File(output, name)
        val metalSource = when {
            name.endsWith(".vert") -> source.replace("clip.y = -clip.y;", "").replace("-aPos.y", "aPos.y")
            name.startsWith("FILTER") -> source.replace("gl_FragCoord",
                "vec4(gl_FragCoord.x, uScreenResolution.y - gl_FragCoord.y, gl_FragCoord.zw)")
            else -> source
        }
        input.writeText(metalSource)
        if ("--sources-only" in args) return
        runTool("glslangValidator", "-V", name, "-o", "$name.spv")
        runTool("spirv-cross", "$name.spv", "--msl", "--msl-ios", "--msl-decoration-binding",
            "--output", "$name.metal")
    }

    for (key in GfxPipelineKey.entries) {
        val (vertex, fragment) = VulkanShaders.shaderSources(key)
        compile("$key.vert", vertex)
        compile("$key.frag", fragment)
    }
    for (filter in GlFilterShaders.ALL_FILTER_KEYS) {
        require(filter.matches(Regex("[a-zA-Z0-9_]+")))
        compile("FILTER_$filter.frag", VulkanFilterShaders.fragmentSource(filter))
    }
}
