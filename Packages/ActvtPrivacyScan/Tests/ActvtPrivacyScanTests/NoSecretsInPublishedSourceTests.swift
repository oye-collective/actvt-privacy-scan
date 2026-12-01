//
//  NoSecretsInPublishedSourceTests.swift
//  ActvtPrivacyScanTests
//

import Foundation
import XCTest
@testable import ActvtPrivacyScan

/// These packages are published, tests included, so nothing in them may look
/// like a credential, not even a made-up one. The tests that need one read it
/// from `Tests/secret-fixtures.local.json`, a file that is never committed
/// (see `SecretFixtures`). This test holds the rule with the scanner itself:
/// any value it would report as a secret, in any text file of this package or
/// of ActvtSessionParsers beside it, fails the build. CI runs it on Linux
/// before every sync, so a fixture written inline stops the publish here.
final class NoSecretsInPublishedSourceTests: XCTestCase {

    func testPublishedPackagesHoldNoSecretShapedText() throws {
        let packages = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // ActvtPrivacyScanTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // ActvtPrivacyScan
            .deletingLastPathComponent()   // Packages
        let roots = ["ActvtPrivacyScan", "ActvtSessionParsers"]
            .map { packages.appendingPathComponent($0, isDirectory: true) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        XCTAssertFalse(roots.isEmpty)

        let detector = RegexPIIDetector()
        var found: [String] = []
        for root in roots {
            for file in Self.textFiles(under: root) {
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                for span in detector.scan(text) where span.category == .secret {
                    let line = text[..<span.range.lowerBound].reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
                    let path = file.path.replacingOccurrences(of: packages.path + "/", with: "")
                    // The place and the size, never the value.
                    found.append("\(path):\(line) (\(text[span.range].count) chars)")
                }
            }
        }
        XCTAssertEqual(found, [], "secret-shaped text in a published package; move it to Tests/secret-fixtures.local.json")
    }

    /// Every file git would publish: build output, the local fixtures file and
    /// anything hidden are left out.
    private static func textFiles(under root: URL) -> [URL] {
        guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                                        options: [.skipsHiddenFiles]) else { return [] }
        var files: [URL] = []
        for case let url as URL in walk {
            if url.lastPathComponent == ".build" { walk.skipDescendants(); continue }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  url.lastPathComponent != SecretFixtures.fileName else { continue }
            files.append(url)
        }
        return files.sorted { $0.path < $1.path }
    }
}
