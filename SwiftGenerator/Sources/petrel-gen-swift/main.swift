import Foundation
import PetrelGenModel
import PetrelGenSwift

// petrel-gen-swift: generates the Swift projection from a Petrel manifest and optionally
// exports the validated lexicon model for the Python Kotlin and Rust generators.
//
//   --manifest PATH               Manifest JSON file (required).
//   --generator-dir DIR           Directory containing bundled `lexicons/` and `manifests/` (default: `generator`).
//   --model-out FILE              Writes the validated lexicon model as JSON (`PETREL_LEXICON_MODEL=FILE`).
//   --model-only                  Export the lexicon model without writing Swift output files.
//   --swift-output DIR            Overrides `swift.output` from the manifest.
//   --lexicon-documents-output DIR Overrides `swift.lexicon_documents.output` from the manifest.
//
// Generated Swift files are written unformatted; run the pinned SwiftFormat afterwards.

struct Options {
    var manifest: String?
    var generatorDirectory = "generator"
    var swiftOutput: String?
    var lexiconDocumentsOutput: String?
    var modelOut: String?
    var modelOnly = false
}

func usage() -> Never {
    FileHandle.standardError.write(Data("""
    usage: petrel-gen-swift --manifest PATH [--generator-dir DIR] [--model-out FILE] [--model-only]
                            [--swift-output DIR] [--lexicon-documents-output DIR]

    """.utf8))
    exit(2)
}

func parseOptions() -> Options {
    var options = Options()
    var arguments = CommandLine.arguments.dropFirst()
    while let flag = arguments.popFirst() {
        switch flag {
        case "--model-only":
            options.modelOnly = true
        case "--manifest":
            guard let value = arguments.popFirst() else { usage() }
            options.manifest = value
        case "--generator-dir":
            guard let value = arguments.popFirst() else { usage() }
            options.generatorDirectory = value
        case "--swift-output":
            guard let value = arguments.popFirst() else { usage() }
            options.swiftOutput = value
        case "--lexicon-documents-output":
            guard let value = arguments.popFirst() else { usage() }
            options.lexiconDocumentsOutput = value
        case "--model-out":
            guard let value = arguments.popFirst() else { usage() }
            options.modelOut = value
        default:
            usage()
        }
    }
    return options
}

func writeFile(_ content: String, to path: String) throws {
    let url = URL(fileURLWithPath: path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(content.utf8).write(to: url, options: .atomic)
}

do {
    let options = parseOptions()
    guard let manifest = options.manifest else { usage() }
    let lexicons = try LexiconSet.load(manifestPath: manifest, generatorDirectory: options.generatorDirectory)
    try lexicons.validate()
    print("Loaded \(lexicons.emit.count) emitted and \(lexicons.reference.count) reference lexicons")

    if let modelOut = options.modelOut {
        try writeFile(lexicons.exportModel(), to: modelOut)
        print("Wrote lexicon model to \(modelOut)")
    }

    if !options.modelOnly {
        let generator = SwiftGenerator(lexicons: lexicons)
        if let output = options.swiftOutput ?? generator.swiftOutputDirectory {
            let files = try generator.wholeTreeFiles() + generator.lexiconFiles()
            let result = try ProjectionWriter.write(files: files, to: output)
            print("Wrote \(result.written) Swift files to \(output) (pruned \(result.pruned) stale)")
        }
        if let documents = try generator.lexiconDocumentsFile() {
            let directory = options.lexiconDocumentsOutput ?? documents.directory
            let result = try ProjectionWriter.write(files: [(documents.path, documents.content)], to: directory)
            print("Wrote \(documents.path) to \(directory) (pruned \(result.pruned) stale)")
        }
    }
} catch {
    FileHandle.standardError.write(Data("petrel-gen-swift: \(error)\n".utf8))
    exit(1)
}
