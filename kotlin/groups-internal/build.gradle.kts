plugins {
    kotlin("jvm")
    kotlin("plugin.serialization")
    id("org.jetbrains.kotlin.plugin.compose")
    `java-library`
}

group = "blue.catbird"
version = rootProject.version

dependencies {
    // Standalone SDK builds place core at the root. Android embeds it as :petrel-kotlin.
    api(findProject(":petrel-kotlin") ?: rootProject)
    api(project(":petrel-groups-kotlin"))
    implementation("androidx.compose.runtime:runtime:1.12.1")
    testImplementation(kotlin("test"))
    testImplementation("io.ktor:ktor-client-mock:3.6.3")
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.11.0")
}

kotlin {
    jvmToolchain(17)
    compilerOptions {
        languageVersion.set(org.jetbrains.kotlin.gradle.dsl.KotlinVersion.KOTLIN_2_2)
        apiVersion.set(org.jetbrains.kotlin.gradle.dsl.KotlinVersion.KOTLIN_2_2)
    }
}

tasks.test {
    useJUnitPlatform()
    filter {
        // Root-scoped `--tests` invocations should not fail the optional Groups Internal module.
        isFailOnNoMatchingTests = false
    }
}
