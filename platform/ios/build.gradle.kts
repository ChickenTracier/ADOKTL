plugins {
    alias(libs.plugins.kotlin.multiplatform)
    alias(libs.plugins.compose.multiplatform)
    alias(libs.plugins.compose.compiler)
}

kotlin {
    listOf(iosArm64(), iosSimulatorArm64()).forEach { target ->
        target.binaries.framework {
            baseName = "AdoktlKit"
            isStatic = true
        }
    }

    sourceSets {
        val iosMain by getting {
            dependencies {
                implementation(project(":core"))
                implementation(project(":render"))
                implementation(project(":ui"))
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
    val tag = rootProject.version.toString()
    inputs.dir(assets)
    inputs.dir(strings)
    inputs.property("version", tag)
    outputs.dir(destination)
    doLast {
        AdoktlPackaging.syncUnpackedResources(assets, strings, tag, destination.get().asFile)
    }
}
