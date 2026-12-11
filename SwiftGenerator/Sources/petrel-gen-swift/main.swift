import Foundation
import PetrelGenModel
import PetrelGenSwift

// petrel-gen-swift: the Swift port of `run.py`. It loads a manifest's lexicons into the shared
// model once, then
//   --model-out FILE     writes that model as JSON for the Python Rust and Kotlin generators
//                        (`PETREL_LEXICON_MODEL=FILE python3 run.py ...`), and
//   --swift-output DIR   writes the generated Swift tree: one file per emitted lexicon plus the
//                        whole-tree files (see SwiftGenerator).
// Generated files are written unformatted; run the pinned SwiftFormat afterwards, as for the
// Python generator.

struct Options {
    var manifest: String?
    var generatorDirectory = "generator"
    var swiftOutput: String?
    var lexiconDocumentsOutput: String?
    var modelOut: String?
}

func usage() -> Never {
    FileHandle.standardError.write(Data("""
    usage: petrel-gen-swift --manifest PATH [--generator-dir DIR] [--model-out FILE]
                            [--swift-output DIR] [--lexicon-documents-output DIR]

    """.utf8))
    exit(2)
}

func parseOptions() -> Options {
    var options = Options()
    var arguments = CommandLine.arguments.dropFirst()
    while let flag = arguments.popFirst() {
        guard let value = arguments.popFirst() else { usage() }
        switch flag {
        case "--manifest": options.manifest = value
        case "--generator-dir": options.generatorDirectory = value
        case "--swift-output": options.swiftOutput = value
        case "--lexicon-documents-output": options.lexiconDocumentsOutput = value
        case "--model-out": options.modelOut = value
        default: usage()
        }
    }
    return options
}

func write(_ content: String, to path: String) throws {
    let url = URL(fileURLWithPath: path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(content.utf8).write(to: url, options: .atomic)
}

if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "replay-renders" {
    // petrel-gen-swift replay-renders RECORDINGS_DIR TEMPLATES_DIR
    do {
        let (calls, mismatches) = try RenderReplay.run(recordingsDirectory: CommandLine.arguments[2], templatesDirectory: CommandLine.arguments[3])
        for mismatch in mismatches {
            print("MISMATCH \(mismatch.lexicon) \(mismatch.template) call \(mismatch.call): \(mismatch.detail)\n")
        }
        print("Replayed \(calls) template renders, \(mismatches.count) mismatched")
        exit(mismatches.isEmpty ? 0 : 1)
    } catch {
        FileHandle.standardError.write(Data("petrel-gen-swift: \(error)\n".utf8))
        exit(1)
    }
}

if CommandLine.arguments.count == 5, CommandLine.arguments[1] == "compare-lexicons" {
    // petrel-gen-swift compare-lexicons MANIFEST GENERATOR_DIR RECORDINGS_DIR
    do {
        let generatorDirectory = CommandLine.arguments[3]
        let lexicons = try LexiconSet.load(manifestPath: CommandLine.arguments[2], generatorDirectory: generatorDirectory)
        let report = try LexiconParity.run(
            generator: SwiftGenerator(lexicons: lexicons),
            templatesDirectory: generatorDirectory + "/templates",
            recordingsDirectory: CommandLine.arguments[4]
        )
        for mismatch in report.mismatches.prefix(12) {
            print("MISMATCH \(mismatch.lexicon): \(mismatch.detail)\n")
        }
        if !report.missingRecordings.isEmpty { print("No recording for: \(report.missingRecordings.joined(separator: ", "))") }
        print("Compared \(report.compared) lexicon files, \(report.mismatches.count) mismatched")
        exit(report.mismatches.isEmpty && report.missingRecordings.isEmpty ? 0 : 1)
    } catch {
        FileHandle.standardError.write(Data("petrel-gen-swift: \(error)\n".utf8))
        exit(1)
    }
}

do {
    let options = parseOptions()
    guard let manifest = options.manifest else { usage() }
    let lexicons = try LexiconSet.load(manifestPath: manifest, generatorDirectory: options.generatorDirectory)
    try lexicons.validate()
    print("Loaded \(lexicons.emit.count) emitted and \(lexicons.reference.count) reference lexicons")

    if let modelOut = options.modelOut {
        try write(lexicons.exportModel(), to: modelOut)
        print("Wrote lexicon model to \(modelOut)")
    }
    let generator = SwiftGenerator(lexicons: lexicons)
    if let output = options.swiftOutput {
        for file in try generator.wholeTreeFiles() + generator.lexiconFiles(templatesDirectory: options.generatorDirectory + "/templates") {
            try write(file.content, to: "\(output)/\(file.path)")
        }
        print("Wrote Swift files to \(output)")
    }
    if let documents = try generator.lexiconDocumentsFile() {
        let directory = options.lexiconDocumentsOutput ?? documents.directory
        if options.lexiconDocumentsOutput != nil || options.swiftOutput != nil {
            try write(documents.content, to: "\(directory)/\(documents.path)")
            print("Wrote \(documents.path) to \(directory)")
        }
    }
} catch {
    FileHandle.standardError.write(Data("petrel-gen-swift: \(error)\n".utf8))
    exit(1)
}
