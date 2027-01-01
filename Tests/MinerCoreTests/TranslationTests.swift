import XCTest

final class TranslationTests: XCTestCase {
    /// Every text in the source code needs a German entry under exactly the
    /// same key. Otherwise macOS silently shows the English text.
    func testEveryTextHasAGermanTranslation() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appending(path: "Resources/de.lproj/Localizable.strings"))
        let table = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
        let german = Set(table.keys.map { $0.replacing("%lld", with: "%@") })
        let verbatim: Set = ["bc1…", "192.168.1.20", "%@", "–", ""]
        let text = #/(?:localized: |Text\(|Button\(|Toggle\(|Picker\(|TextField\(|row\(|field\(|\? |: )"([^"\n]*)"/#

        var used: Set<String> = []
        for folder in ["SatoshiMiner", "MinerCore"] {
            let path = root.appending(path: "Sources/\(folder)")
            for file in try FileManager.default.contentsOfDirectory(at: path, includingPropertiesForKeys: nil) {
                let isView = file.lastPathComponent == "PanelView.swift"
                let source = try String(contentsOf: file, encoding: .utf8).replacing(#/\\\([^()]*\)/#, with: "%@")
                for match in source.matches(of: text) where isView || match.0.hasPrefix("localized") {
                    used.insert(String(match.1))
                }
            }
        }
        XCTAssertGreaterThan(used.count, 40)
        XCTAssertEqual(used.subtracting(verbatim).subtracting(german), [])
    }
}
