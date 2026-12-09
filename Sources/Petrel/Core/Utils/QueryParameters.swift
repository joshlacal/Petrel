//
//  QueryParameters.swift
//  Petrel
//
//  Created by Josh LaCalamito on 11/20/23.
//

import Foundation

public protocol Parametrizable: Sendable {
    /// Wire names of query parameters whose Lexicon name is not a valid Swift
    /// identifier, keyed by the property that carries them (`["maxAge": "max-age"]`).
    /// A property that is not listed is sent under its own name.
    static var queryParameterNames: [String: String] { get }

    /// Encodes this parameter set as URL query items.
    func asQueryItems() -> [URLQueryItem]
}

public extension Parametrizable {
    static var queryParameterNames: [String: String] { [:] }
}

private func unwrapOptional(_ value: Any) -> Any? {
    let mirror = Mirror(reflecting: value)
    if mirror.displayStyle == .optional {
        return mirror.children.first?.value
    }
    return value
}

public extension Parametrizable {
    func asQueryItems() -> [URLQueryItem] {
        _mirrorAsQueryItems()
    }
}

internal extension Parametrizable {
    func _mirrorAsQueryItems() -> [URLQueryItem] {
        let mirror = Mirror(reflecting: self)
        let wireNames = Self.queryParameterNames
        return mirror.children.flatMap { child -> [URLQueryItem] in
            guard let propertyName = child.label else { return [] }
            let label = wireNames[propertyName] ?? propertyName
            guard let unwrapped = unwrapOptional(child.value) else { return [] }

            if let array = unwrapped as? [QueryParameterConvertible] {
                return array.map { $0.asQueryItem(name: label) }.compactMap { $0 }
            } else if let value = unwrapped as? QueryParameterConvertible {
                return [value.asQueryItem(name: label)].compactMap { $0 }
            } else if let seq = unwrapped as? any Sequence {
                var items: [URLQueryItem] = []
                for element in seq {
                    if let value = element as? QueryParameterConvertible {
                        value.asQueryItem(name: label).map { items.append($0) }
                    } else if let raw = (element as? any RawRepresentable)?.rawValue {
                        items.append(URLQueryItem(name: label, value: String(describing: raw)))
                    } else {
                        reportUnencodable(element, label: label)
                    }
                }
                return items
            } else if let raw = (unwrapped as? any RawRepresentable)?.rawValue {
                return [URLQueryItem(name: label, value: String(describing: raw))]
            }

            reportUnencodable(unwrapped, label: label)
            return []
        }
    }
}

/// A leaf with no query encoding would otherwise leave the request without a trace
/// (or, as an array element, go out as its debug description). The fix is a
/// `QueryParameterConvertible` conformance for its type.
private func reportUnencodable(_ value: Any, label: String) {
    let message = "Parametrizable.asQueryItems(): '\(label)' is a \(type(of: value)), "
        + "which has no query encoding; the parameter is not sent"
    LogManager.logError(message, category: .network)
    assertionFailure(message)
}

/// A value that can be encoded into a single URL query parameter.
public protocol QueryParameterConvertible {
    func asQueryItem(name: String) -> URLQueryItem?
}

public extension QueryParameterConvertible where Self: RawRepresentable, RawValue == String {
    @inlinable
    func asQueryItem(name: String) -> URLQueryItem? {
        URLQueryItem(name: name, value: rawValue)
    }
}

/// Static, reflection-free helpers for encoding typed query parameters into `[URLQueryItem]`.
public enum QueryParameterEncoder {
    @inlinable
    public static func append<T: QueryParameterConvertible>(
        _ value: T,
        name: String,
        to items: inout [URLQueryItem]
    ) {
        if let item = value.asQueryItem(name: name) {
            items.append(item)
        }
    }

    @inlinable
    public static func append<T: QueryParameterConvertible>(
        _ value: T?,
        name: String,
        to items: inout [URLQueryItem]
    ) {
        if let value, let item = value.asQueryItem(name: name) {
            items.append(item)
        }
    }

    @inlinable
    public static func append<T: QueryParameterConvertible>(
        _ values: [T],
        name: String,
        to items: inout [URLQueryItem]
    ) {
        for element in values {
            if let item = element.asQueryItem(name: name) {
                items.append(item)
            }
        }
    }

    @inlinable
    public static func append<T: QueryParameterConvertible>(
        _ values: [T]?,
        name: String,
        to items: inout [URLQueryItem]
    ) {
        guard let values else { return }
        for element in values {
            if let item = element.asQueryItem(name: name) {
                items.append(item)
            }
        }
    }
}

extension String: QueryParameterConvertible {
    @inlinable
    public func asQueryItem(name: String) -> URLQueryItem? {
        URLQueryItem(name: name, value: self)
    }
}

extension Bool: QueryParameterConvertible {
    @inlinable
    public func asQueryItem(name: String) -> URLQueryItem? {
        URLQueryItem(name: name, value: self ? "true" : "false")
    }
}

extension Int: QueryParameterConvertible {
    @inlinable
    public func asQueryItem(name: String) -> URLQueryItem? {
        URLQueryItem(name: name, value: String(self))
    }
}

extension CID: QueryParameterConvertible {
    @inlinable
    public func asQueryItem(name: String) -> URLQueryItem? {
        URLQueryItem(name: name, value: string)
    }
}

extension ATProtocolDate: QueryParameterConvertible {
    @inlinable
    public func asQueryItem(name: String) -> URLQueryItem? {
        URLQueryItem(name: name, value: iso8601String)
    }
}

public extension Optional where Wrapped: QueryParameterConvertible {
    @inlinable
    func asQueryItem(name: String) -> URLQueryItem? {
        switch self {
        case let .some(value):
            return value.asQueryItem(name: name)
        case .none:
            return nil
        }
    }
}
