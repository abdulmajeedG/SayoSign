import XCTest
@testable import SayoSign

@MainActor
final class UpdateVersionTests: XCTestCase {
    func testNormalizesReleaseTags() {
        XCTAssertEqual(UpdateStore.normalizedVersion("V1.2.1"), "1.2.1")
        XCTAssertEqual(UpdateStore.normalizedVersion("v1.3.0"), "1.3.0")
        XCTAssertEqual(UpdateStore.normalizedVersion("  1.3.0\n"), "1.3.0")
    }

    func testComparesNumericVersions() {
        XCTAssertEqual(UpdateStore.compareVersions("1.3.0", "1.2.1"), 1)
        XCTAssertEqual(UpdateStore.compareVersions("V1.2.1", "1.2.1"), 0)
        XCTAssertEqual(UpdateStore.compareVersions("1.2", "1.2.0"), 0)
        XCTAssertEqual(UpdateStore.compareVersions("1.10.0", "1.9.9"), 1)
        XCTAssertEqual(UpdateStore.compareVersions("1.2.1", "1.3.0"), -1)
        XCTAssertEqual(UpdateStore.compareVersions("1.3.0-beta", "1.3.0"), 0)
    }

    func testComparesDifferentComponentCounts() {
        XCTAssertEqual(UpdateStore.compareVersions("2.0", "1.99.99"), 1)
        XCTAssertEqual(UpdateStore.compareVersions("1.0", "1.0.1"), -1)
    }
}

@MainActor
final class GreetingTests: XCTestCase {
    private func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func date(hour: Int, minute: Int = 0) throws -> Date {
        try XCTUnwrap(utcCalendar().date(from: DateComponents(year: 2026, month: 11, day: 28,
                                                                hour: hour, minute: minute)))
    }

    func testGreetingFollowsTheLocalHour() throws {
        let calendar = utcCalendar()
        XCTAssertEqual(Greeting.key(for: try date(hour: 5), calendar: calendar), "Good morning")
        XCTAssertEqual(Greeting.key(for: try date(hour: 11, minute: 59), calendar: calendar), "Good morning")
        XCTAssertEqual(Greeting.key(for: try date(hour: 12), calendar: calendar), "Good afternoon")
        XCTAssertEqual(Greeting.key(for: try date(hour: 16, minute: 59), calendar: calendar), "Good afternoon")
        XCTAssertEqual(Greeting.key(for: try date(hour: 17), calendar: calendar), "Good evening")
        XCTAssertEqual(Greeting.key(for: try date(hour: 1), calendar: calendar), "Good evening")
        XCTAssertEqual(Greeting.key(for: try date(hour: 4, minute: 59), calendar: calendar), "Good evening")
    }
}

@MainActor
final class SigningStageTests: XCTestCase {
    func testEngineStagesMapToTheFourRealSteps() {
        XCTAssertEqual(SigningStage(engineStage: "copy"), .preparing)
        XCTAssertEqual(SigningStage(engineStage: "prepare"), .processing)
        XCTAssertEqual(SigningStage(engineStage: "inject"), .processing)
        XCTAssertEqual(SigningStage(engineStage: "sign"), .signing)
        XCTAssertEqual(SigningStage(engineStage: "zip"), .completing)
        XCTAssertEqual(SigningStage(engineStage: ""), .preparing)
        XCTAssertEqual(SigningStage(engineStage: "Requesting profile from Apple"), .processing)
    }

    func testHumanStageTextKeepsProcessingWithoutInventingProgress() {
        XCTAssertNil(SigningStage.known("Requesting profile from Apple"))
        XCTAssertEqual(SigningStage(engineStage: "Requesting profile from Apple").rawValue, 1)
        XCTAssertEqual(SigningStage.allCases.compactMap { SigningStage.known($0.titleKey) }.count, 0)
    }
}

@MainActor
final class IPAImportTests: XCTestCase {
    private var fixtures: [URL] = []

    override func tearDown() async throws {
        for url in fixtures {
            try? FileManager.default.removeItem(at: url)
        }
        fixtures = []
        try await super.tearDown()
    }

    func testValidIPABecomesAvailableInLibrary() async throws {
        let state = AppState()
        let bundleID = "com.sayosign.importfixture.\(UUID().uuidString.lowercased())"
        let ipa = try makeIPA(displayName: "Import Fixture", bundleID: bundleID)
        let before = state.library.count

        await state.importIPA(ipa)

        XCTAssertEqual(state.library.count, before + 1, "A valid IPA should be added exactly once")
        let imported = try XCTUnwrap(state.library.first { $0.bundleID == bundleID })
        XCTAssertEqual(imported.name, "Import Fixture")
        XCTAssertEqual(imported.version, "9.9.9")
        XCTAssertEqual(imported.build, "42")
        XCTAssertTrue(FileManager.default.fileExists(atPath: Paths.library.appendingPathComponent(imported.id.uuidString).path))

        state.deleteLibrary(imported)
    }

    func testInvalidFileIsRejectedWithoutAddingARow() async throws {
        let state = AppState()
        let bogus = FileManager.default.temporaryDirectory.appendingPathComponent("bogus-\(UUID().uuidString).ipa")
        try Data("not an ipa".utf8).write(to: bogus)
        fixtures.append(bogus)
        let before = state.library.count

        await state.importIPA(bogus)

        XCTAssertEqual(state.library.count, before, "An invalid archive must not enter the library")
        XCTAssertFalse(state.library.contains { $0.name == bogus.lastPathComponent })
        let prefix = L("Could not import this IPA. %@").components(separatedBy: "%@").first ?? ""
        XCTAssertTrue(state.toast?.hasPrefix(prefix) == true,
                      "The user should see a clear import error in the active language")
    }

    func testReimportingSameBundleReplacesTheExistingCopy() async throws {
        let state = AppState()
        let bundleID = "com.sayosign.duplicate.\(UUID().uuidString.lowercased())"
        let first = try makeIPA(displayName: "Fixture One", bundleID: bundleID)
        let second = try makeIPA(displayName: "Fixture Two", bundleID: bundleID)
        let before = state.library.count

        await state.importIPA(first)
        await state.importIPA(second)

        XCTAssertEqual(state.library.count, before + 1, "The same bundle ID should not create a duplicate row")
        XCTAssertEqual(state.library.filter { $0.bundleID == bundleID }.count, 1)
        XCTAssertEqual(state.library.first { $0.bundleID == bundleID }?.name, "Fixture Two")

        if let imported = state.library.first(where: { $0.bundleID == bundleID }) {
            state.deleteLibrary(imported)
        }
    }

    private func makeIPA(displayName: String, bundleID: String) throws -> URL {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("fixture-\(UUID().uuidString)", isDirectory: true)
        let app = root.appendingPathComponent("Payload/Fixture.app", isDirectory: true)
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleDisplayName": displayName,
            "CFBundleName": displayName,
            "CFBundleIdentifier": bundleID,
            "CFBundleExecutable": "Fixture",
            "CFBundleShortVersionString": "9.9.9",
            "CFBundleVersion": "42",
            "MinimumOSVersion": "15.0"
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: app.appendingPathComponent("Info.plist"))
        try Data("fixture".utf8).write(to: app.appendingPathComponent("Fixture"))
        let out = root.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString).ipa")
        try SayoCore.zip(root, to: out, level: 1)
        fixtures.append(out)
        fixtures.append(root)
        return out
    }
}
