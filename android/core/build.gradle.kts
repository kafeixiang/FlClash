import org.gradle.process.ExecSpec
import org.jetbrains.kotlin.gradle.dsl.JvmTarget
import java.io.ByteArrayOutputStream
import javax.inject.Inject

plugins {
    id("com.android.library")
}

android {
    namespace = "com.follow.clash.core"
    compileSdk = libs.versions.compileSdk.get().toInt()
    ndkVersion = libs.versions.ndkVersion.get()

    defaultConfig {
        minSdk = libs.versions.minSdk.get().toInt()
        consumerProguardFiles("consumer-rules.pro")
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    sourceSets {
        // Unit tests live under android/tests/ instead of each module's src/test.
        getByName("test").java.setSrcDirs(listOf("../tests/core"))
        getByName("test").kotlin.setSrcDirs(listOf("../tests/core"))
    }
}

kotlin {
    compilerOptions {
        jvmTarget.set(JvmTarget.JVM_17)
    }
}

val isWindows = System.getProperty("os.name").startsWith("Windows")

val buildConfig =
    providers.fileContents(rootProject.layout.projectDirectory.file("../build_config.yaml")).asText.map { text ->
        text.lines()
            .mapNotNull { Regex("""^(\w+):\s*(.*?)\s*$""").find(it)?.destructured }
            .associate { (key, value) -> key to value.trim('"', '\'') }
    }

class CargoAbi(
    val triple: String,
    val abi: String,
    val clangPrefix: String,
    val goarch: String,
)

val cargoAbiByPlatform =
    linkedMapOf(
        "android-arm" to CargoAbi("armv7-linux-androideabi", "armeabi-v7a", "armv7a-linux-androideabi", "arm"),
        "android-arm64" to CargoAbi("aarch64-linux-android", "arm64-v8a", "aarch64-linux-android", "arm64"),
        "android-x64" to CargoAbi("x86_64-linux-android", "x86_64", "x86_64-linux-android", "amd64"),
    )

val cargoAbis =
    (rootProject.findProperty("target-platform") as String?)
        ?.split(",")
        ?.map { cargoAbiByPlatform[it.trim()] ?: throw GradleException("No Core for Flutter target platform $it") }
        ?: cargoAbiByPlatform.values.toList()

fun toolPath(
    tool: String,
    extraDirectories: List<String>,
    missing: String,
) = providers.provider {
    val name = if (isWindows) "$tool.exe" else tool
    val searchPath = System.getenv("PATH").orEmpty().split(File.pathSeparator) + extraDirectories
    searchPath
        .filter { it.isNotEmpty() }
        .map { File(it, name) }
        .firstOrNull { it.canExecute() }
        ?.path
        ?: throw GradleException(missing)
}

val home: String = System.getProperty("user.home")

val cargoExecutablePath =
    toolPath(
        "cargo",
        listOf("$home/.cargo/bin", "/opt/homebrew/bin", "/usr/local/bin"),
        "The Android Core is built with cargo, which needs Rust on PATH",
    )

val goExecutablePath =
    toolPath(
        "go",
        listOf("/opt/homebrew/bin", "/usr/local/go/bin", "/usr/local/bin"),
        "The Tailscale library in the Android Core is built with Go, which needs Go on PATH",
    )

// An object, not a script function: a task class that calls a script function becomes an inner
// class, which Gradle cannot instantiate.
object Ndk {
    fun bin(ndk: File): File =
        ndk.resolve("toolchains/llvm/prebuilt").listFiles()?.firstOrNull { it.isDirectory }?.resolve("bin")
            ?: throw GradleException("The NDK at $ndk has no prebuilt toolchain")
}

abstract class CargoBuild : DefaultTask() {
    @get:Inject
    abstract val execOperations: ExecOperations

    @get:InputFiles
    @get:PathSensitive(PathSensitivity.RELATIVE)
    abstract val sources: ConfigurableFileCollection

    @get:Internal
    abstract val workspace: DirectoryProperty

    @get:Internal
    abstract val glue: DirectoryProperty

    @get:Internal
    abstract val cargoExecutable: Property<String>

    @get:Internal
    abstract val checkoutDirectory: DirectoryProperty

    @get:Input
    abstract val triples: ListProperty<String>

    @get:Input
    abstract val abis: ListProperty<String>

    @get:Input
    abstract val clangPrefixes: ListProperty<String>

    @get:Input
    abstract val androidApi: Property<Int>

    @get:Internal
    abstract val ndkDirectory: DirectoryProperty

    @get:Input
    abstract val ndkVersion: Property<String>

    @get:Input
    abstract val productName: Property<String>

    @get:OutputDirectory
    abstract val outputDirectory: DirectoryProperty

    @TaskAction
    fun build() {
        val ndk = ndkDirectory.get().asFile
        val bin = Ndk.bin(ndk)
        val host = bin.parentFile
        val api = androidApi.get()
        val output = outputDirectory.get().asFile
        output.deleteRecursively()
        val prefixes = pathPrefixes()
        val rustflags =
            System.getenv("CARGO_ENCODED_RUSTFLAGS")?.takeIf { it.isNotEmpty() }?.split('\u001f')
                ?: System.getenv("RUSTFLAGS").orEmpty().split(Regex("\\s+")).filter { it.isNotEmpty() }
        val fileMaps = prefixes.filterNot { (from, _) -> from.any(Char::isWhitespace) }.map { (from, to) -> "-ffile-prefix-map=$from=$to" }
        triples.get().indices.forEach { index ->
            val triple = triples.get()[index]
            val abi = abis.get()[index]
            val underscored = triple.replace('-', '_')
            val target = workspace.get().asFile.resolve(System.getenv("CARGO_TARGET_DIR")?.ifEmpty { null } ?: "target")
            val release = target.resolve("$triple/release")
            val clang = bin.resolve("${clangPrefixes.get()[index]}$api-clang").path
            // boring-sys assembles its own Android CMake arguments, which recent CMake rejects at link time,
            // and it honours a toolchain file instead.
            val toolchain = temporaryDir.resolve("$abi.toolchain.cmake")
            toolchain.writeText(
                """
                set(ANDROID_ABI "$abi")
                set(ANDROID_PLATFORM "android-$api")
                include("${ndk.resolve("build/cmake/android.toolchain.cmake").path.replace('\\', '/')}")
                """.trimIndent(),
            )
            val ndkEnvironment: ExecSpec.() -> Unit = {
                // The glue builds in another directory, where a relative CARGO_TARGET_DIR would point elsewhere.
                environment("CARGO_TARGET_DIR", target.path)
                environment("ANDROID_NDK_HOME", ndk.path)
                environment("ANDROID_NDK_ROOT", ndk.path)
                environment("CC_$underscored", clang)
                environment("CXX_$underscored", "$clang++")
                environment("AR_$underscored", bin.resolve("llvm-ar").path)
                environment("CARGO_TARGET_${underscored.uppercase()}_LINKER", clang)
                environment("CMAKE_TOOLCHAIN_FILE_$underscored", toolchain.path)
                // bindgen runs the host's libclang, which does not know the NDK sysroot.
                environment(
                    "BINDGEN_EXTRA_CLANG_ARGS_$underscored",
                    "--sysroot=${host.resolve("sysroot").path} --target=${clangPrefixes.get()[index]}$api",
                )
                // The APK ships no libc++_shared.so for boring-sys to load.
                environment("BORING_BSSL_RUST_CPPLIB", "c++_static")
                environment("CONCORD_PRODUCT_NAME", productName.get())
                environment(
                    "CARGO_ENCODED_RUSTFLAGS",
                    (rustflags + prefixes.map { (from, to) -> "--remap-path-prefix=$from=$to" }).joinToString("\u001f"),
                )
                listOf("CFLAGS", "CXXFLAGS").map { "${it}_$underscored" }.forEach { name ->
                    environment(name, (listOfNotNull(System.getenv(name)) + fileMaps + "-DNDEBUG").joinToString(" "))
                }
            }
            execOperations.exec {
                ndkEnvironment()
                workingDir(workspace)
                commandLine(cargoExecutable.get(), "build", "--release", "--locked", "--target", triple, "-p", "concord-android")
            }
            execOperations.exec {
                ndkEnvironment()
                workingDir(glue)
                environment("CONCORD_LIB_DIR", release.path)
                commandLine(cargoExecutable.get(), "build", "--release", "--locked", "--target", triple)
            }
            listOf("libconcord.so", "libcore_jni.so").forEach { library ->
                release.resolve(library).copyTo(output.resolve("$abi/$library"), overwrite = true)
            }
        }
    }

    // Mirrors plugins/setup/setup_hooks/lib/src/path_remap.dart, which the desktop Core and Helper builds use.
    private fun pathPrefixes(): List<Pair<String, String>> {
        val cargo = File(cargoExecutable.get())
        val rustcPath = cargo.resolveSibling(cargo.name.replace("cargo", "rustc")).path

        fun rustc(vararg args: String): String {
            val out = ByteArrayOutputStream()
            execOperations.exec {
                workingDir(workspace)
                commandLine(rustcPath, *args)
                standardOutput = out
            }
            return out.toString().trim()
        }
        val commit = Regex("^commit-hash: (\\S+)$", RegexOption.MULTILINE).find(rustc("-vV"))?.groupValues?.get(1) ?: "unknown"
        val home = System.getenv("HOME") ?: System.getenv("USERPROFILE")
        val cargoHome = System.getenv("CARGO_HOME") ?: home?.let { "$it/.cargo" }
        return listOfNotNull(
            home?.let { File(it) to "~" },
            checkoutDirectory.get().asFile to ".",
            cargoHome?.let { File(it) to "/cargo" },
            File(rustc("--print", "sysroot")).resolve("lib/rustlib/src/rust") to "/rustc/$commit",
        ).flatMap { (directory, placeholder) ->
            listOf(directory.absoluteFile.normalize(), directory.canonicalFile).distinct().map { it.path to placeholder }
        }
    }
}

/** Builds the Tailscale library Concord loads on demand, with the script Concord keeps beside it. */
abstract class TsnetBuild : DefaultTask() {
    @get:Inject
    abstract val execOperations: ExecOperations

    @get:InputFiles
    @get:PathSensitive(PathSensitivity.RELATIVE)
    abstract val sources: ConfigurableFileCollection

    @get:Internal
    abstract val library: DirectoryProperty

    @get:Internal
    abstract val goExecutable: Property<String>

    @get:Input
    abstract val goarches: ListProperty<String>

    @get:Input
    abstract val abis: ListProperty<String>

    @get:Input
    abstract val clangPrefixes: ListProperty<String>

    @get:Input
    abstract val androidApi: Property<Int>

    @get:Internal
    abstract val ndkDirectory: DirectoryProperty

    @get:Input
    abstract val ndkVersion: Property<String>

    @get:OutputDirectory
    abstract val outputDirectory: DirectoryProperty

    @TaskAction
    fun build() {
        val bin = Ndk.bin(ndkDirectory.get().asFile)
        val output = outputDirectory.get().asFile
        output.deleteRecursively()
        abis.get().forEachIndexed { index, abi ->
            execOperations.exec {
                environment("GO", goExecutable.get())
                environment("CC", bin.resolve("${clangPrefixes.get()[index]}${androidApi.get()}-clang").path)
                environment("GOARM", "7")
                commandLine("sh", library.get().file("build.sh").asFile.path, "android", goarches.get()[index], output.resolve(abi).path)
            }
        }
    }
}

val concordWorkspace =
    buildConfig.map { config ->
        rootProject.layout.projectDirectory.dir("..").asFile.resolve(config["concord_dir"] ?: "concord")
    }

val tsnetLibrary =
    tasks.register<TsnetBuild>("tsnetLibrary") {
        val directory = concordWorkspace.map { it.resolve("crates/tsnet/go") }
        sources.from(directory.map { fileTree(it) })
        library.set(layout.dir(directory))
        goExecutable.set(goExecutablePath)
        goarches.set(cargoAbis.map { it.goarch })
        abis.set(cargoAbis.map { it.abi })
        clangPrefixes.set(cargoAbis.map { it.clangPrefix })
        androidApi.set(libs.versions.minSdk.get().toInt())
        ndkDirectory.set(androidComponents.sdkComponents.ndkDirectory)
        ndkVersion.set(libs.versions.ndkVersion)
        outputDirectory.set(layout.buildDirectory.dir("tsnet/jniLibs"))
    }

val cargoCore =
    tasks.register<CargoBuild>("cargoCore") {
        sources.from(concordWorkspace.map { fileTree(it) { exclude("target/**") } })
        sources.from(fileTree("jni") { exclude("target/**") })
        workspace.set(layout.dir(concordWorkspace))
        glue.set(layout.projectDirectory.dir("jni"))
        checkoutDirectory.set(rootProject.layout.projectDirectory.dir(".."))
        cargoExecutable.set(cargoExecutablePath)
        triples.set(cargoAbis.map { it.triple })
        abis.set(cargoAbis.map { it.abi })
        clangPrefixes.set(cargoAbis.map { it.clangPrefix })
        androidApi.set(libs.versions.minSdk.get().toInt())
        ndkDirectory.set(androidComponents.sdkComponents.ndkDirectory)
        ndkVersion.set(libs.versions.ndkVersion)
        productName.set(buildConfig.map { it["product_name"] ?: "FlClash" })
        outputDirectory.set(layout.buildDirectory.dir("cargo/jniLibs"))
    }

androidComponents {
    onVariants { variant ->
        variant.sources.jniLibs?.addGeneratedSourceDirectory(cargoCore, CargoBuild::outputDirectory)
        variant.sources.jniLibs?.addGeneratedSourceDirectory(tsnetLibrary, TsnetBuild::outputDirectory)
    }
}

dependencies {
    implementation(libs.gson)
    testImplementation(libs.junit)
}
