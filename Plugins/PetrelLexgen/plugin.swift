import Foundation
import PackagePlugin

/// `swift package petrel-lexgen`: generates Swift types and XRPC calls from Lexicon JSON
/// files, for a package that depends on Petrel.
///
/// The generator is `petrel-gen-swift` in the `SwiftGenerator/` package shipped with the
/// Petrel checkout. The plugin builds it into its own plugin work directory (so the Petrel
/// checkout may be read-only) and runs it from the caller's package directory, so every path
/// in the manifest is relative to the package that invokes the command.
@main
struct PetrelLexgen: CommandPlugin {
    func performCommand(context: PluginContext, arguments: [String]) throws {
        let options = try Options(arguments)
        if options.showHelp {
            Diagnostics.remark(Options.usage)
            return
        }

        let packageDirectory = context.package.directoryURL
        let manifest = URL(fileURLWithPath: options.manifest, relativeTo: packageDirectory).standardizedFileURL
        guard FileManager.default.fileExists(atPath: manifest.path) else {
            throw LexgenError("no generation manifest at \(manifest.path)\n\n\(Options.usage)")
        }

        // Plugins/PetrelLexgen/plugin.swift -> the Petrel checkout this plugin ships in.
        let petrelRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let swiftGeneratorPackage = petrelRoot.appendingPathComponent("SwiftGenerator")
        let generatorDirectory = petrelRoot.appendingPathComponent("generator")
        guard FileManager.default.fileExists(atPath: swiftGeneratorPackage.appendingPathComponent("Package.swift").path) else {
            throw LexgenError("the Petrel SwiftGenerator package is missing at \(swiftGeneratorPackage.path)")
        }
        guard FileManager.default.fileExists(atPath: generatorDirectory.path) else {
            throw LexgenError("the Petrel generator directory is missing at \(generatorDirectory.path)")
        }

        let executable = try prepareGenerator(
            context: context,
            swiftGeneratorPackage: swiftGeneratorPackage,
            workDirectory: context.pluginWorkDirectoryURL,
            verbose: options.verbose
        )

        try run(
            executable.path,
            [
                "--manifest", manifest.path,
                "--generator-dir", generatorDirectory.path,
            ],
            in: packageDirectory,
            quiet: !options.verbose
        )
        Diagnostics.remark("petrel-lexgen: generated Swift sources from \(manifest.lastPathComponent)")
    }

    /// Resolves `PETREL_GEN_SWIFT` if set, otherwise builds `petrel-gen-swift` from
    /// `SwiftGenerator/` into the plugin work directory.
    private func prepareGenerator(
        context: PluginContext,
        swiftGeneratorPackage: URL,
        workDirectory: URL,
        verbose: Bool
    ) throws -> URL {
        if let override = ProcessInfo.processInfo.environment["PETREL_GEN_SWIFT"], !override.isEmpty {
            let url = URL(fileURLWithPath: override)
            guard FileManager.default.isExecutableFile(atPath: url.path) else {
                throw LexgenError("PETREL_GEN_SWIFT is not an executable file: \(url.path)")
            }
            return url
        }

        let scratchDir = workDirectory.appendingPathComponent("swift-generator-build")
        let swiftExecutable: String
        let swiftPrefix: [String]
        if let swiftTool = try? context.tool(named: "swift") {
            swiftExecutable = swiftTool.url.path
            swiftPrefix = []
        } else {
            swiftExecutable = "/usr/bin/env"
            swiftPrefix = ["swift"]
        }

        let commonBuildArgs = swiftPrefix + [
            "build",
            "--package-path", swiftGeneratorPackage.path,
            "--scratch-path", scratchDir.path,
            "-c", "release",
            "--product", "petrel-gen-swift",
        ]

        try run(swiftExecutable, commonBuildArgs, in: workDirectory, quiet: !verbose)
        let binPath = try capture(swiftExecutable, commonBuildArgs + ["--show-bin-path"], in: workDirectory)
        let binary = URL(fileURLWithPath: binPath).appendingPathComponent("petrel-gen-swift")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            throw LexgenError("petrel-gen-swift binary was not found at \(binary.path) after building SwiftGenerator")
        }
        return binary
    }

    private func run(_ executable: String, _ arguments: [String], in directory: URL, quiet: Bool) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw LexgenError("\(URL(fileURLWithPath: executable).lastPathComponent) \(arguments.joined(separator: " ")) failed:\n\(text)")
        }
        if !quiet, !text.isEmpty {
            Diagnostics.remark(text)
        }
    }

    private func capture(_ executable: String, _ arguments: [String], in directory: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw LexgenError("\(executable) \(arguments.joined(separator: " ")) failed")
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private struct Options {
    static let usage = """
    usage: swift package --allow-writing-to-package-directory --allow-network-connections all:443 \\
               petrel-lexgen [--manifest <path>] [--verbose]

      --manifest <path>   Generation manifest, relative to the package directory.
                          Default: lexgen.json
      --verbose           Print the generator's output

    Network access is used once, to resolve the SwiftGenerator package dependencies into
    the plugin's work directory. Set PETREL_GEN_SWIFT to reuse a prebuilt binary offline.
    """

    var manifest = "lexgen.json"
    var verbose = false
    var showHelp = false

    init(_ arguments: [String]) throws {
        var remaining = arguments[...]
        while let argument = remaining.popFirst() {
            switch argument {
            case "--manifest":
                guard let value = remaining.popFirst() else { throw LexgenError("--manifest needs a path") }
                manifest = value
            case "--verbose":
                verbose = true
            case "--help", "-h":
                showHelp = true
            default:
                throw LexgenError("unknown argument '\(argument)'\n\n\(Options.usage)")
            }
        }
    }
}

private struct LexgenError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}
