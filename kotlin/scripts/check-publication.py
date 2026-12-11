"""Stage the SDK locally and compile a consumer that only depends on Petrel."""
import json
from pathlib import Path
import subprocess
import tempfile
from xml.etree import ElementTree
from zipfile import ZipFile

SDK = Path(__file__).resolve().parents[1]


def verify_archives(repository):
    pom, = repository.glob("blue/catbird/petrel-kotlin/*/*.pom")
    model = ElementTree.parse(pom)
    version = model.findtext("{*}version")
    dependencies = {
        dep.findtext("{*}artifactId")
        for dep in model.findall("./{*}dependencies/{*}dependency")
        if dep.findtext("{*}scope", "compile") == "compile"
    }
    required = {"kotlinx-coroutines-core-jvm", "kotlinx-serialization-json-jvm", "ktor-client-core-jvm"}
    if not required <= dependencies:
        raise ValueError(f"Maven compile dependencies missing: {required - dependencies}")
    variants = json.loads(pom.with_suffix(".module").read_text())["variants"]
    api = next(v for v in variants if v["name"] == "apiElements")
    modules = {dep["module"] for dep in api["dependencies"]}
    required_modules = {name.removesuffix("-jvm") for name in required}
    if not required_modules <= modules:
        raise ValueError(f"Gradle API dependencies missing: {required_modules - modules}")
    license_text = (SDK.parent / "LICENSE").read_bytes()
    archives = {
        "": "blue/catbird/petrel/client/ATProtoClient.class",
        "-sources": "blue/catbird/petrel/core/repo/RepositoryWriter.kt",
        "-javadoc": "petrel-kotlin/blue.catbird.petrel.core.repo/-repository-writer/index.html",
    }
    for classifier, entry in archives.items():
        jar = pom.parent / f"petrel-kotlin-{version}{classifier}.jar"
        with ZipFile(jar) as archive:
            if archive.read("META-INF/LICENSE") != license_text or not archive.read(entry):
                raise ValueError(f"License or expected SDK content missing from {jar.name}")
    return version


def check():
    with tempfile.TemporaryDirectory(prefix="petrel-publication-") as work:
        root = Path(work)
        repository = root / "maven"
        gradle = str(SDK / "gradlew")
        subprocess.run([gradle, f"-Dmaven.repo.local={repository}", "publishMavenPublicationToMavenLocal"],
                       cwd=SDK, check=True)
        version = verify_archives(repository)

        # Reuse plugin and dependency resolution, excluding the SDK's project tree.
        settings_prefix = (SDK / "settings.gradle.kts").read_text().split("rootProject.name =", 1)[0]
        (root / "settings.gradle.kts").write_text(settings_prefix)
        with (root / "settings.gradle.kts").open("a") as settings:
            settings.write('''
rootProject.name = "external-package-check"
dependencyResolutionManagement.repositories {
    exclusiveContent {
        forRepository { maven { url = uri("maven") } }
        filter { includeGroup("blue.catbird") }
    }
}
''')
        (root / "build.gradle.kts").write_text(f'''
plugins {{ kotlin("jvm"); application }}
kotlin {{ jvmToolchain(17) }}
application {{ mainClass.set("ConsumerKt") }}
dependencies {{ implementation("blue.catbird:petrel-kotlin:{version}") }}
''')
        source = root / "src/main/kotlin/Consumer.kt"
        source.parent.mkdir(parents=True)
        source.write_text('''
import blue.catbird.petrel.client.ATProtoClient
import blue.catbird.petrel.core.cbor.AtprotoDataValue
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.generated.AppBskyFeedGetTimelineParameters
import blue.catbird.petrel.generated.AppBskyFeedPost
import blue.catbird.petrel.generated.ComAtprotoRepoPutRecordInput
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposMessageUnion
import blue.catbird.petrel.generated.getTimeline
import blue.catbird.petrel.network.xrpcPages
import blue.catbird.petrel.generated.subscribeRepos
import io.ktor.client.HttpClient
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.count
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.JsonPrimitive

fun main() {
    val client = ATProtoClient()
    val transport = HttpClient()
    try {
        val pages = xrpcPages(AppBskyFeedGetTimelineParameters(), maxPages = 0, fetch = client.app.bsky.feed::getTimeline)
        runBlocking { check(pages.count() == 0) }
        val form = ComAtprotoRepoPutRecordInput.serializer()
        val input = Json.decodeFromString(form, """{"repo":"did:plc:a","collection":"app.bsky.feed.post","rkey":"self","record":{}}""")
        check(Json.encodeToJsonElement(form, input.copy(swapRecordIsExplicitNull = true)).jsonObject["swapRecord"] === JsonNull)
        val postCodec = AppBskyFeedPost.serializer()
        val jsonWithExtensions = Json { ignoreUnknownKeys = true }
        val post = jsonWithExtensions.decodeFromString(postCodec,
            """{"text":"before","createdAt":"2024-01-01T00:00:00.000Z","future":{"version":2}}""")
        check(jsonWithExtensions.encodeToJsonElement(postCodec, post.copy(text = "after")).jsonObject["future"] == post.extraFields["future"])
        check("future" in post.extraFields)
        // Subscriptions are cold. Constructing one exercises the generated API without dialing a relay.
        val events: Flow<ComAtprotoSyncSubscribeReposMessageUnion> =
            client.com.atproto.sync.subscribeRepos(websocketClient = transport)
        val json: JsonElement = AtprotoDataValue.Text("published SDK").toJsonElement()
        check(json == JsonPrimitive("published SDK"))
        // K-256 signing loads libsecp256k1 from the natives the published metadata brings in.
        val key = ATProtoCrypto.generateKeyPair(ATProtoCurve.K256)
        val message = "published SDK".encodeToByteArray()
        check(ATProtoCrypto.verify(key.toDidKey(), message, key.sign(message)))
        println("Verified published SDK, including " + events.javaClass.simpleName)
    } finally {
        transport.close()
        client.close()
    }
}
''')
        subprocess.run([gradle, "--offline", "run"], cwd=root, check=True)


if __name__ == "__main__":
    check()
