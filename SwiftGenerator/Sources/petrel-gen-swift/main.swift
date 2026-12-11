import Foundation
import PetrelGenModel
import PetrelGenSwift

// petrel-gen-swift: the Swift port of `run.py`. It loads a manifest's lexicons into the shared
// model once, then
//   --model-out FILE     writes that model as JSON for the Python Rust and Kotlin generators
//                        (`PETREL_LEXICON_MODEL=FILE python3 run.py ...`), and
//   --swift-output DIR   writes the Swift files the port covers so far (see SwiftGenerator).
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
        for file in try generator.wholeTreeFiles() {
            try write(file.content, to: "\(output)/\(file.path)")
        }
        print("Wrote whole-tree Swift files to \(output)")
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
