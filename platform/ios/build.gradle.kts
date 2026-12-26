plugins {
    alias(libs.plugins.kotlin.multiplatform)
    alias(libs.plugins.compose.multiplatform)
    alias(libs.plugins.compose.compiler)
}

kotlin {
    jvm()
    listOf(iosArm64(), iosSimulatorArm64(), iosX64()).forEach { target ->
        target.binaries.framework {
            baseName = "AdoktlKit"
            isStatic = true
        }
    }

    applyDefaultHierarchyTemplate()
    sourceSets {
        val jvmMain by getting {
            dependencies {
                implementation(project(":render"))
                implementation(compose.runtime)
            }
        }
        val iosMain by getting {
            dependencies {
                implementation(project(":core"))
                implementation(project(":render"))
                implementation(project(":ui"))
                implementation(libs.compose.material3)
                implementation(libs.compose.ui)
                implementation(libs.compose.foundation)
            }
        }
    }
}

val syncIosResources by tasks.registering {
    val assets = rootProject.file("shared-assets")
    val strings = rootProject.file("shared-i18n/full")
    val destination = layout.buildDirectory.dir("bundle/adoktl")
    val tag = project(":core").version.toString()
    inputs.dir(assets)
    inputs.dir(strings)
    inputs.property("version", tag)
    outputs.dir(destination)
    doLast {
        AdoktlPackaging.syncUnpackedResources(assets, strings, tag, destination.get().asFile)
    }
}

val compileMetalShaders by tasks.registering(JavaExec::class) {
    val compilation = kotlin.targets.getByName("jvm").compilations.getByName("main")
    classpath(compilation.output.allOutputs, compilation.runtimeDependencyFiles)
    mainClass.set("com.adoktl.ios.MetalShadersKt")
    val output = layout.buildDirectory.dir("metal")
    inputs.property("sourcesOnly", providers.gradleProperty("ios.shaderSourcesOnly").isPresent)
    outputs.dir(output)
    args(output.get().asFile.absolutePath)
    doFirst {
        output.get().asFile.listFiles()?.filter { it.extension == "metal" }?.forEach { it.delete() }
    }
    if (providers.gradleProperty("ios.shaderSourcesOnly").isPresent) {
        args("--sources-only")
        outputs.upToDateWhen { false }
    }
}

val generateXcodeProject by tasks.registering(Copy::class) {
    group = "build"
    description = "Prepare the ADOKTL iOS application project for Xcode."
    from("xcode")
    into(layout.buildDirectory.dir("xcode/ADOKTL.xcodeproj"))
}
