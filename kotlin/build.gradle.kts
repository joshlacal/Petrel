import kotlinx.benchmark.gradle.JvmBenchmarkTarget

buildscript {
    // The Android app compiles this directory as a subproject and uses its own plugin classpath.
    if (project == rootProject) {
        repositories { mavenCentral() }
        dependencies { classpath("org.jetbrains.dokka:dokka-gradle-plugin:2.3.1") }
    }
}

plugins {
    kotlin("jvm")
    kotlin("plugin.serialization")
    kotlin("plugin.allopen")
    id("org.jetbrains.kotlin.plugin.compose")
    id("org.jetbrains.kotlinx.benchmark") version "0.5.0"
    `java-library`
    `maven-publish`
}

group = "blue.catbird"
// The release version lives in this directory's gradle.properties (petrelVersion). It is read from
// the file so the value also applies when the Android app includes this directory as a subproject.
val petrelVersion: String = providers.fileContents(layout.projectDirectory.file("gradle.properties")).asText.get()
    .lineSequence()
    .map { it.trim() }
    .firstOrNull { it.startsWith("petrelVersion=") }
    ?.substringAfter('=')
    ?.trim()
    ?: error("kotlin/gradle.properties must define petrelVersion")
version = providers.gradleProperty("version").orNull?.takeIf { it != "unspecified" } ?: petrelVersion

// JMH requires classes annotated with @State to be non-final
allOpen {
    annotation("org.openjdk.jmh.annotations.State")
}

// Dedicated source set for benchmarks to avoid leaking into published jars
sourceSets {
    create("benchmark")
}

tasks.withType<ProcessResources> {
    duplicatesStrategy = DuplicatesStrategy.INCLUDE
}

dependencies {
    // Kotlin standard library
    api(kotlin("stdlib"))

    // Compose runtime (required for Compose compiler stability metadata)
    implementation("androidx.compose.runtime:runtime:1.12.1")

    // Kotlin Coroutines
    api("org.jetbrains.kotlinx:kotlinx-coroutines-core:1.11.0")

    // Kotlin Serialization for JSON and CBOR (DAG-CBOR WebSocket frames).
    // 1.12+ is built with Kotlin 2.4, which the Catbird Android app's Kotlin
    // 2.2 compiler cannot read; keep this at the newest 2.3-built release.
    api("org.jetbrains.kotlinx:kotlinx-serialization-json:1.13.0")
    implementation("org.jetbrains.kotlinx:kotlinx-serialization-cbor:1.13.0")

    // Ktor client for HTTP networking
    api("io.ktor:ktor-client-core:3.6.3")
    implementation("io.ktor:ktor-client-cio:3.6.3") // CIO engine
    implementation("io.ktor:ktor-client-okhttp:3.6.3") // Bind public-network requests to vetted DNS answers.
    // JetstreamClient takes a caller OkHttpClient; 5.x provides Response.socket for the upgrade.
    api("com.squareup.okhttp3:okhttp:5.5.1")
    constraints {
        // ktor-client-okhttp (runtime only) needs okio 3.18.2; okhttp alone asks for 3.18.1.
        // Publishing the constraint keeps a consumer's compile and runtime classpaths on one okio.
        api("com.squareup.okio:okio:3.18.2")
    }
    implementation("io.ktor:ktor-client-content-negotiation:3.6.3")
    implementation("io.ktor:ktor-serialization-kotlinx-json:3.6.3")
    implementation("io.ktor:ktor-client-logging:3.6.3")
    implementation("io.ktor:ktor-client-websockets:3.6.3")

    // secp256k1 private-key operations (signing, public-key derivation, key generation)
    // run in bitcoin-core libsecp256k1 through ACINQ's JNI bindings. The API jar is pure
    // Kotlin; the native library comes from per-platform jars. They are listed directly
    // because the `secp256k1-kmp-jni-jvm` aggregator's Gradle metadata declares JVM 21
    // although every class in the chain targets Java 8. The published POM carries the
    // desktop/server natives (linux x86_64/aarch64, macOS universal, Windows x86_64). The
    // Catbird Android app compiles this directory as a subproject and adds
    // `secp256k1-kmp-jni-android` itself, so desktop natives stay out of the APK.
    implementation("fr.acinq.secp256k1:secp256k1-kmp-jvm:0.26.0")
    val secp256k1JvmNatives = listOf("linux", "darwin", "mingw").map { "fr.acinq.secp256k1:secp256k1-kmp-jni-jvm-$it:0.24.0" }
    secp256k1JvmNatives.forEach { natives ->
        if (project == rootProject) runtimeOnly(natives)
        testRuntimeOnly(natives)
        "benchmarkRuntimeOnly"(natives)
    }

    // Testing
    testImplementation(kotlin("test"))
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.11.0")
    testImplementation("io.ktor:ktor-client-mock:3.6.3")
    // A third engine for the caller-supplied socket tests: it ignores maxFrameSize instead of rejecting it.
    testImplementation("io.ktor:ktor-client-java:3.6.3")
    // Loopback WebSocket server for subscription/Jetstream transport tests.
    testImplementation("io.ktor:ktor-server-cio:3.6.3")
    testImplementation("io.ktor:ktor-server-websockets:3.6.3")

    // Benchmark runtime
    "benchmarkImplementation"("org.jetbrains.kotlinx:kotlinx-benchmark-runtime:0.5.0")
}

kotlin {
    jvmToolchain(17)
    // The Catbird Android app includes this project as a source subproject and
    // compiles it with its own Kotlin 2.2 plugin. Holding the language and API
    // level at 2.2 makes this standalone build reject anything that compiler
    // would not accept.
    compilerOptions {
        languageVersion.set(org.jetbrains.kotlin.gradle.dsl.KotlinVersion.KOTLIN_2_2)
        apiVersion.set(org.jetbrains.kotlin.gradle.dsl.KotlinVersion.KOTLIN_2_2)
    }
    // Allows benchmarks to access all internal models, functions, and serializers from main
    target.compilations.getByName("benchmark")
        .associateWith(target.compilations.getByName("main"))
}

java {
    withSourcesJar()
}

// The standalone SDK build owns publication, including the HTML API reference,
// and locks resolved dependency versions for reproducible CI and OSV scanning.
if (project == rootProject) {
    dependencyLocking {
        lockAllConfigurations()
    }
    apply(plugin = "org.jetbrains.dokka")
    java.withJavadocJar()
    tasks.named<Jar>("javadocJar") {
        from(tasks.named("dokkaGeneratePublicationHtml"))
    }
    tasks.register("resolveDependencyLocks") {
        group = "verification"
        description = "Resolves all lockable configurations to verify or update gradle.lockfile"
        notCompatibleWithConfigurationCache("Filters configurations at execution time")
        doLast {
            configurations.filter { it.isCanBeResolved }.forEach { it.resolve() }
        }
    }
}

tasks.withType<Jar>().matching { it.name in setOf("jar", "sourcesJar", "javadocJar") }.configureEach {
    from(layout.projectDirectory.files("../LICENSE", "../LICENSE-MIT", "../LICENSE-APACHE")) {
        into("META-INF")
    }
}

tasks.test {
    useJUnitPlatform()
    val liveInterop = providers.environmentVariable("PETREL_TS_INTEROP_DIR").isPresent
    inputs.property("liveNodeInterop", liveInterop)
    if (liveInterop) {
        outputs.upToDateWhen { false }
        outputs.doNotCacheIf("Live interop must run against the requested reference client") { true }
    }
}

tasks.register<JavaExec>("runOAuthLoopbackServer") {
    group = "verification"
    description = "Start the Kotlin OAuth development server on loopback for interoperability tests"
    classpath = sourceSets.main.get().runtimeClasspath
    mainClass.set("blue.catbird.petrel.oauth.server.JdkOAuthLoopbackServer")
}

publishing {
    // Local staging area for the Maven Central bundle (scripts/central-bundle.py).
    repositories {
        maven {
            name = "centralStaging"
            url = uri(layout.buildDirectory.dir("central-staging"))
        }
    }
    publications {
        create<MavenPublication>("maven") {
            from(components["java"])

            pom {
                name.set("petrel-kotlin")
                description.set("Kotlin SDK for the AT Protocol and Bluesky, generated from the official lexicons")
                url.set("https://github.com/joshlacal/Petrel")
                licenses {
                    license {
                        name.set("MIT License")
                        url.set("https://opensource.org/licenses/MIT")
                    }
                    license {
                        name.set("Apache License, Version 2.0")
                        url.set("https://www.apache.org/licenses/LICENSE-2.0")
                    }
                }
                developers {
                    developer {
                        id.set("joshlacal")
                        name.set("Josh LaCalamito")
                    }
                }
                scm {
                    url.set("https://github.com/joshlacal/Petrel")
                    connection.set("scm:git:https://github.com/joshlacal/Petrel.git")
                    developerConnection.set("scm:git:ssh://git@github.com/joshlacal/Petrel.git")
                }
            }
        }
    }
}

// Signing is required by Maven Central but must not break local/CI builds:
// only active when a key is provided (ORG_GRADLE_PROJECT_signingKey /
// ORG_GRADLE_PROJECT_signingPassword environment variables).
if (providers.gradleProperty("signingKey").isPresent) {
    apply(plugin = "signing")
    configure<SigningExtension> {
        useInMemoryPgpKeys(
            providers.gradleProperty("signingKey").get(),
            providers.gradleProperty("signingPassword").orNull ?: ""
        )
        sign(extensions.getByType<PublishingExtension>().publications["maven"])
    }
}

benchmark {
    targets {
        register("benchmark") {
            this as JvmBenchmarkTarget
            jmhVersion = "1.37"
        }
    }
    configurations {
        named("main") {
            warmups = 2
            iterations = 3
            iterationTime = 1
            iterationTimeUnit = "s"
            reportFormat = "text"
        }
        register("smoke") {
            warmups = 1
            iterations = 1
            iterationTime = 500
            iterationTimeUnit = "ms"
            reportFormat = "text"
        }
    }
}

// Custom task to execute JMH with GC profiling to capture B/op
tasks.register<JavaExec>("benchmarkGc") {
    group = "benchmark"
    description = "Executes benchmarks with JMH GC profiler to measure heap allocations (B/op)"
    dependsOn("benchmarkBenchmarkJar")
    mainClass.set("org.openjdk.jmh.Main")
    classpath(fileTree(layout.buildDirectory.dir("benchmarks")) {
        include("**/*-JMH.jar")
    })
    val filter = providers.gradleProperty("benchmarkFilter").orNull ?: ".*"
    args("-prof", "gc", "-f", "1", "-wi", "2", "-i", "3", filter)
}
