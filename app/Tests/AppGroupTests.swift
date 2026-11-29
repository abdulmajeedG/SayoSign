import XCTest
import Security
@testable import SayoSign

// MARK: - Fixtures

private enum AppGroupFixture {
    static let team = "TESTTEAM01"

    static func profile(appID: String, groups: [String]?, cert: Data, name: String = "App Groups Test") -> Data {
        var entitlements: [String: Any] = [
            "application-identifier": appID,
            "com.apple.developer.team-identifier": team,
            "keychain-access-groups": ["\(team).*"],
            "get-task-allow": false
        ]
        if let groups {
            entitlements["com.apple.security.application-groups"] = groups
        }
        let plist: [String: Any] = [
            "Name": name,
            "TeamName": "SayoSign Test Team",
            "TeamIdentifier": [team],
            "ExpirationDate": Date(timeIntervalSinceNow: 365 * 24 * 3600),
            "CreationDate": Date(),
            "Platform": ["iOS"],
            "UUID": UUID().uuidString,
            "Entitlements": entitlements,
            "DeveloperCertificates": [cert]
        ]
        return try! PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    static func makeIdentity() throws -> Identity {
        // Unit tests run in an unsigned host, where the simulator keychain
        // rejects permanent items. An ephemeral RSA key is enough to exercise
        // the signing pipeline and needs no keychain entitlement.
        var error: Unmanaged<CFError>?
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048
        ]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw SayoError("Cannot create test RSA key: \(error?.takeRetainedValue().localizedDescription ?? "unknown")")
        }
        let pub = try XCTUnwrap(LocalCA.publicDER(key))
        let der = try XCTUnwrap(LocalCA.buildCert(serial: UInt64.random(in: 1...UInt64(UInt32.max)),
                                                  issuer: "SayoSign Test Team",
                                                  subject: "SayoSign Test Team",
                                                  days: 365, pub: pub, issuerPub: pub,
                                                  ca: false, dns: nil, ip: nil, signer: key))
        let details = try XCTUnwrap(SayoCore.certDetails(der))
        return Identity(key: key, certificate: der, details: details)
    }

    static func makeApp(mainProfile: Data, extensionProfile: Data) throws -> URL {
        let fm = FileManager.default
        let host = try XCTUnwrap(Bundle.main.executableURL)
        let root = fm.temporaryDirectory.appendingPathComponent("appgroups-\(UUID().uuidString)", isDirectory: true)
        let app = root.appendingPathComponent("Payload/Test.app", isDirectory: true)
        let widget = app.appendingPathComponent("PlugIns/Widget.appex", isDirectory: true)
        try fm.createDirectory(at: widget, withIntermediateDirectories: true)

        try fm.copyItem(at: host, to: app.appendingPathComponent("Test"))
        try fm.copyItem(at: host, to: widget.appendingPathComponent("Widget"))

        let mainInfo: [String: Any] = [
            "CFBundleIdentifier": "com.sayosign.appgroups.fixture",
            "CFBundleExecutable": "Test",
            "CFBundleName": "App Groups Fixture",
            "CFBundleDisplayName": "App Groups Fixture",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "CFBundlePackageType": "APPL",
            "MinimumOSVersion": "15.0"
        ]
        let widgetInfo: [String: Any] = [
            "CFBundleIdentifier": "com.sayosign.appgroups.fixture.widget",
            "CFBundleExecutable": "Widget",
            "CFBundleName": "Widget",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "CFBundlePackageType": "XPC!",
            "MinimumOSVersion": "15.0",
            "NSExtension": ["NSExtensionPointIdentifier": "com.apple.widgetkit-extension"]
        ]
        try PropertyListSerialization.data(fromPropertyList: mainInfo, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Info.plist"))
        try PropertyListSerialization.data(fromPropertyList: widgetInfo, format: .xml, options: 0)
            .write(to: widget.appendingPathComponent("Info.plist"))
        try extensionProfile.write(to: widget.appendingPathComponent("embedded.mobileprovision"))
        return app
    }

    struct SignedEntitlements {
        let xml: [String: Any]
        let der: Data?
    }

    static func entitlements(in binary: URL) throws -> SignedEntitlements {
        let data = try Data(contentsOf: binary)
        func u32(_ offset: Int) throws -> UInt32 {
            guard offset >= 0, offset + 4 <= data.count else {
                throw SayoError("Invalid Mach-O offset \(offset)")
            }
            return UInt32(data[offset]) | UInt32(data[offset + 1]) << 8
                | UInt32(data[offset + 2]) << 16 | UInt32(data[offset + 3]) << 24
        }
        // Mach-O headers/load commands are little-endian, but every field
        // inside the code-signing SuperBlob is big-endian as defined by Apple.
        func be32(_ offset: Int) throws -> UInt32 {
            guard offset >= 0, offset + 4 <= data.count else {
                throw SayoError("Invalid code signature offset \(offset)")
            }
            return UInt32(data[offset]) << 24 | UInt32(data[offset + 1]) << 16
                | UInt32(data[offset + 2]) << 8 | UInt32(data[offset + 3])
        }

        let magic = try u32(0)
        guard magic == 0xfeedfacf else {
            throw SayoError("Test executable is not a 64-bit Mach-O (magic \(String(magic, radix: 16)))")
        }
        let ncmds = Int(try u32(16))
        var cursor = 32
        var signatureOffset = -1
        for _ in 0..<ncmds {
            let cmd = try u32(cursor)
            let size = Int(try u32(cursor + 4))
            guard size >= 8 else { throw SayoError("Invalid Mach-O load command") }
            if cmd == 0x1d {
                signatureOffset = Int(try u32(cursor + 8))
            }
            cursor += size
        }
        guard signatureOffset >= 0 else { throw SayoError("No code signature load command") }
        guard try be32(signatureOffset) == 0xfade0cc0 else {
            throw SayoError("Invalid code signature SuperBlob")
        }
        let count = Int(try be32(signatureOffset + 8))
        var xmlData: Data?
        var derData: Data?
        for index in 0..<count {
            let entry = signatureOffset + 12 + index * 8
            let offset = signatureOffset + Int(try be32(entry + 4))
            let length = Int(try be32(offset + 4))
            guard length >= 8, offset + length <= data.count else {
                throw SayoError("Invalid code signature blob")
            }
            let blobMagic = try be32(offset)
            if blobMagic == 0xfade7171 {
                xmlData = data.subdata(in: (offset + 8)..<(offset + length))
            } else if blobMagic == 0xfade7172 {
                derData = data.subdata(in: (offset + 8)..<(offset + length))
            }
        }
        let xml = try XCTUnwrap(xmlData, "Signed executable has no entitlements blob")
        let plist = try PropertyListSerialization.propertyList(from: xml, options: [], format: nil)
        let dictionary = try XCTUnwrap(plist as? [String: Any])
        return SignedEntitlements(xml: dictionary, der: derData)
    }
}

// MARK: - Profile parsing

final class AppGroupProfileTests: XCTestCase {
    func testProfileExtractionAndCMSWrapper() throws {
        let identity = try AppGroupFixture.makeIdentity()
        let groups = ["group.com.sayosign.main", "group.com.sayosign.secondary"]
        let profile = AppGroupFixture.profile(appID: "\(AppGroupFixture.team).*", groups: groups,
                                              cert: identity.certificate)

        let details = try XCTUnwrap(SayoCore.profileDetails(profile))
        XCTAssertEqual(details.authorizedAppGroups, groups)

        // The real .mobileprovision is CMS-wrapped. The parser must find the
        // embedded plist even when arbitrary bytes surround it.
        var wrapped = Data("CMS-DUMMY-DATA".utf8)
        wrapped.append(profile)
        wrapped.append(Data("CMS-DUMMY-TRAILER".utf8))
        XCTAssertEqual(SayoCore.profileDetails(wrapped)?.authorizedAppGroups, groups)
    }

    func testLegacyProfileWithoutAppGroupsStillDecodes() throws {
        let now = Date().timeIntervalSinceReferenceDate
        let legacy: [String: Any] = [
            "name": "Legacy profile",
            "teamName": "Legacy team",
            "teamID": "TESTTEAM01",
            "appID": "TESTTEAM01.*",
            "expiration": now + 86400,
            "creation": now,
            "devices": [],
            "allDevices": false,
            "getTaskAllow": false,
            "entitlementKeys": ["application-identifier"]
        ]
        let data = try JSONSerialization.data(withJSONObject: legacy)
        let profile = try JSONDecoder().decode(ProfileDetails.self, from: data)
        XCTAssertTrue(profile.authorizedAppGroups.isEmpty)
    }

    func testProfileWithoutAppGroupsAndMalformedProfile() throws {
        let identity = try AppGroupFixture.makeIdentity()
        let profile = AppGroupFixture.profile(appID: "\(AppGroupFixture.team).*", groups: nil,
                                              cert: identity.certificate)
        let details = try XCTUnwrap(SayoCore.profileDetails(profile))
        XCTAssertTrue(details.authorizedAppGroups.isEmpty)
        XCTAssertNil(SayoCore.profileDetails(Data("not a provisioning profile".utf8)))
    }
}

// MARK: - Editor model

final class AppGroupEditorTests: XCTestCase {
    func testAuthorizedGroupsAreSelectedAndDeduplicated() {
        var model = AppGroupsModel(authorized: ["group.com.sayosign.a", "group.com.sayosign.a", "group.com.sayosign.b"])
        XCTAssertEqual(model.entries.count, 2)
        XCTAssertEqual(model.requested, ["group.com.sayosign.a", "group.com.sayosign.b"])
        XCTAssertEqual(model.authorizedCount, 2)

        model.toggle("group.com.sayosign.a")
        XCTAssertEqual(model.requested, ["group.com.sayosign.b"])
    }

    func testAddingAuthorizedGroupAndRejectingDuplicates() {
        var model = AppGroupsModel(authorized: ["group.com.sayosign.authorized"])
        model.remove("group.com.sayosign.authorized")
        XCTAssertNil(model.add("group.com.sayosign.authorized"), "A removed authorized group can be added back")
        XCTAssertEqual(model.entries.count, 1)
        XCTAssertEqual(model.add("group.com.sayosign.authorized"), .duplicate)

        XCTAssertEqual(model.add("group.com.sayosign.manual"), .unauthorized)
        XCTAssertEqual(model.entries.first(where: { $0.identifier == "group.com.sayosign.manual" })?.authorized, false)
        XCTAssertEqual(model.add("group.com.sayosign.manual"), .duplicate)
        XCTAssertEqual(model.add("not-a-group"), .invalidFormat)
    }

    func testUnauthorizedAndInvalidGroupsAreNotRequested() {
        var model = AppGroupsModel(authorized: ["group.com.sayosign.authorized"])
        XCTAssertEqual(model.add("group.com.sayosign.unauthorized"), .unauthorized)
        XCTAssertTrue(model.hasUnauthorized)
        XCTAssertEqual(model.requested, ["group.com.sayosign.authorized"])

        let before = model.entries.count
        XCTAssertEqual(model.add("not-a-group"), .invalidFormat)
        XCTAssertEqual(model.add("group."), .invalidFormat)
        XCTAssertEqual(model.add("group.com..bad"), .invalidFormat)
        XCTAssertEqual(model.add("group.com bad"), .invalidFormat)
        XCTAssertEqual(model.entries.count, before)
    }

    func testRemovingGroups() {
        var model = AppGroupsModel(authorized: ["group.com.sayosign.a", "group.com.sayosign.b"])
        model.remove("group.com.sayosign.a")
        XCTAssertEqual(model.requested, ["group.com.sayosign.b"])
        XCTAssertFalse(model.entries.contains { $0.identifier == "group.com.sayosign.a" })
    }
}

// MARK: - Signing pipeline

final class AppGroupSigningTests: XCTestCase {
    func testSignsMainAppAndExtensionWithTheirOwnAppGroups() throws {
        let identity = try AppGroupFixture.makeIdentity()
        let mainProfile = AppGroupFixture.profile(
            appID: "\(AppGroupFixture.team).*",
            groups: ["group.com.sayosign.main", "group.com.sayosign.shared"],
            cert: identity.certificate,
            name: "Main profile"
        )
        let extensionProfile = AppGroupFixture.profile(
            appID: "\(AppGroupFixture.team).com.sayosign.appgroups.fixture.widget",
            groups: ["group.com.sayosign.widget"],
            cert: identity.certificate,
            name: "Widget profile"
        )
        let app = try AppGroupFixture.makeApp(mainProfile: mainProfile, extensionProfile: extensionProfile)
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent().deletingLastPathComponent()) }

        var options = SayoCore.SignOptions()
        options.manageAppGroups = true
        // Duplicate deliberately: the engine must keep a single entry.
        options.appGroups = ["group.com.sayosign.main", "group.com.sayosign.main"]
        try SayoCore.signApp(app: app, profile: mainProfile, identity: identity, options: options) { _, _ in }

        let main = try AppGroupFixture.entitlements(in: app.appendingPathComponent("Test"))
        let widget = try AppGroupFixture.entitlements(
            in: app.appendingPathComponent("PlugIns/Widget.appex/Widget")
        )

        XCTAssertEqual(main.xml["com.apple.security.application-groups"] as? [String],
                       ["group.com.sayosign.main"])
        XCTAssertEqual(main.xml["application-identifier"] as? String,
                       "TESTTEAM01.com.sayosign.appgroups.fixture")
        XCTAssertEqual(main.xml["com.apple.developer.team-identifier"] as? String, "TESTTEAM01")
        XCTAssertEqual(main.xml["keychain-access-groups"] as? [String],
                       ["TESTTEAM01.com.sayosign.appgroups.fixture"])
        XCTAssertEqual(main.xml["get-task-allow"] as? Bool, false)

        XCTAssertEqual(widget.xml["com.apple.security.application-groups"] as? [String],
                       ["group.com.sayosign.widget"])
        XCTAssertEqual(widget.xml["application-identifier"] as? String,
                       "TESTTEAM01.com.sayosign.appgroups.fixture.widget")
        XCTAssertFalse((widget.xml["com.apple.security.application-groups"] as? [String] ?? [])
            .contains("group.com.sayosign.main"),
                       "The main App Groups must not be copied into an extension")

        XCTAssertNotNil(main.der?.range(of: Data("group.com.sayosign.main".utf8)))
        XCTAssertNotNil(main.der?.range(of: Data("keychain-access-groups".utf8)))
        XCTAssertNotNil(widget.der?.range(of: Data("group.com.sayosign.widget".utf8)))
        XCTAssertNil(widget.der?.range(of: Data("group.com.sayosign.main".utf8)))

        let preservedWidget = try Data(contentsOf: app.appendingPathComponent("PlugIns/Widget.appex/embedded.mobileprovision"))
        XCTAssertEqual(preservedWidget, extensionProfile, "The extension's own profile must be preserved")
        let installedMain = try Data(contentsOf: app.appendingPathComponent("embedded.mobileprovision"))
        XCTAssertEqual(installedMain, mainProfile)
    }

    func testRejectsUnauthorizedAppGroupBeforeSigning() throws {
        let identity = try AppGroupFixture.makeIdentity()
        let mainProfile = AppGroupFixture.profile(
            appID: "\(AppGroupFixture.team).*",
            groups: ["group.com.sayosign.main"],
            cert: identity.certificate
        )
        let extensionProfile = AppGroupFixture.profile(
            appID: "\(AppGroupFixture.team).com.sayosign.appgroups.fixture.widget",
            groups: ["group.com.sayosign.widget"],
            cert: identity.certificate
        )
        let app = try AppGroupFixture.makeApp(mainProfile: mainProfile, extensionProfile: extensionProfile)
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent().deletingLastPathComponent()) }

        var options = SayoCore.SignOptions()
        options.manageAppGroups = true
        options.appGroups = ["group.com.sayosign.unauthorized"]

        XCTAssertThrowsError(try SayoCore.signApp(app: app, profile: mainProfile, identity: identity, options: options) { _, _ in }) { error in
            XCTAssertTrue(error.localizedDescription.lowercased().contains("not authorized"),
                          "Expected an authorization error, got: \(error.localizedDescription)")
        }
    }

    func testProfileWithoutAppGroupsSignsWithoutAnAppGroupsKey() throws {
        let identity = try AppGroupFixture.makeIdentity()
        let mainProfile = AppGroupFixture.profile(
            appID: "\(AppGroupFixture.team).*",
            groups: nil,
            cert: identity.certificate
        )
        let extensionProfile = AppGroupFixture.profile(
            appID: "\(AppGroupFixture.team).com.sayosign.appgroups.fixture.widget",
            groups: ["group.com.sayosign.widget"],
            cert: identity.certificate
        )
        let app = try AppGroupFixture.makeApp(mainProfile: mainProfile, extensionProfile: extensionProfile)
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent().deletingLastPathComponent()) }

        try SayoCore.signApp(app: app, profile: mainProfile, identity: identity, options: SayoCore.SignOptions()) { _, _ in }

        let main = try AppGroupFixture.entitlements(in: app.appendingPathComponent("Test"))
        XCTAssertNil(main.xml["com.apple.security.application-groups"])
        let widget = try AppGroupFixture.entitlements(in: app.appendingPathComponent("PlugIns/Widget.appex/Widget"))
        XCTAssertEqual(widget.xml["com.apple.security.application-groups"] as? [String],
                       ["group.com.sayosign.widget"])
    }

    func testExistingSigningPreservesProfileAppGroupsWhenNotManaged() throws {
        let identity = try AppGroupFixture.makeIdentity()
        let mainProfile = AppGroupFixture.profile(
            appID: "\(AppGroupFixture.team).*",
            groups: ["group.com.sayosign.main", "group.com.sayosign.shared"],
            cert: identity.certificate
        )
        let extensionProfile = AppGroupFixture.profile(
            appID: "\(AppGroupFixture.team).com.sayosign.appgroups.fixture.widget",
            groups: ["group.com.sayosign.widget"],
            cert: identity.certificate
        )
        let app = try AppGroupFixture.makeApp(mainProfile: mainProfile, extensionProfile: extensionProfile)
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent().deletingLastPathComponent()) }

        try SayoCore.signApp(app: app, profile: mainProfile, identity: identity, options: SayoCore.SignOptions()) { _, _ in }

        let main = try AppGroupFixture.entitlements(in: app.appendingPathComponent("Test"))
        XCTAssertEqual(main.xml["com.apple.security.application-groups"] as? [String],
                       ["group.com.sayosign.main", "group.com.sayosign.shared"],
                       "Without explicit management the profile's existing App Groups must be preserved")
    }
}
