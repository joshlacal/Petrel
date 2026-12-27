import Foundation
import PetrelGenModel
import PetrelGenTemplate

/// The Swift Jinja templates bundled in `PetrelGenSwift`, rendered by `PetrelGenTemplate`.
public final class SwiftTemplates {
    public let environment: TemplateEnvironment

    /// Loads the Swift Jinja templates bundled with `PetrelGenSwift`.
    public convenience init() {
        guard let url = Bundle.module.url(forResource: "Templates", withExtension: nil) else {
            preconditionFailure("PetrelGenSwift bundle is missing Resources/Templates")
        }
        self.init(templatesDirectory: url.path)
    }

    public init(templatesDirectory: String) {
        environment = TemplateEnvironment { name in
            let path = templatesDirectory + "/" + name
            guard let data = FileManager.default.contents(atPath: path), let source = String(data: data, encoding: .utf8) else {
                throw TemplateError.notFound(path)
            }
            return source
        }
        SwiftTemplateFilters.install(into: environment)
    }

    public func render(_ template: String, context: TemplateDict) throws -> String {
        try environment.render(template, context: context)
    }
}
