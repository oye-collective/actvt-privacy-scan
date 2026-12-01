//
//  SecretFixtures.swift
//  ActvtPrivacyScanTests
//

import Foundation
import XCTest

/// The credential-shaped values the tests feed the scanner. They live in
/// `Tests/secret-fixtures.local.json`, which git ignores, so no published copy
/// of this package holds one (`NoSecretsInPublishedSourceTests`). Where the
/// file is missing (a fresh clone, the public repo's CI) each test that needs
/// it is skipped. The file maps a name to a string, a list of strings, or a
/// list of `[text, expected value]` pairs.
enum SecretFixtures {
    static let fileName = "secret-fixtures.local.json"

    /// Beside the test target's folder, so SwiftPM never treats it as a source.
    static let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent(fileName)

    static func string(_ name: String) throws -> String {
        try value(name, as: String.self)
    }

    static func strings(_ name: String) throws -> [String] {
        try value(name, as: [String].self)
    }

    static func pairs(_ name: String) throws -> [(String, String)] {
        try value(name, as: [[String]].self).map { pair in
            guard pair.count == 2 else { throw Missing(name: name) }
            return (pair[0], pair[1])
        }
    }

    /// A name the file doesn't have is a broken fixture, so it fails the test
    /// rather than skipping it.
    struct Missing: Error, CustomStringConvertible {
        let name: String
        var description: String { "\(SecretFixtures.fileName) has no usable \"\(name)\"" }
    }

    private static func value<T>(_ name: String, as: T.Type) throws -> T {
        guard let data = try? Data(contentsOf: url) else {
            throw XCTSkip("\(fileName) is not present: this test needs credential-shaped values, which are never committed")
        }
        let all = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let value = all?[name] as? T else { throw Missing(name: name) }
        return value
    }
}
