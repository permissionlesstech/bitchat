//
// AppInfoPlistContractTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import XCTest
@testable import bitchat

final class AppInfoPlistContractTests: XCTestCase {
    private func loadAppInfoPlist() throws -> [String: Any] {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let repoRoot = testFileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let plistURL = repoRoot.appendingPathComponent("bitchat/Info.plist")
        let data = try Data(contentsOf: plistURL)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        return try XCTUnwrap(plist as? [String: Any])
    }

    func test_infoPlistOmitsUIRequiresFullScreen() throws {
        let plist = try loadAppInfoPlist()
        XCTAssertNil(
            plist["UIRequiresFullScreen"],
            "UIRequiresFullScreen letterboxes bitchat on iPhone Duo's inner display and must stay omitted."
        )
    }

    func test_infoPlistPinsSingleScene() throws {
        let plist = try loadAppInfoPlist()
        let manifest = try XCTUnwrap(plist["UIApplicationSceneManifest"] as? [String: Any])
        XCTAssertEqual(manifest["UIApplicationSupportsMultipleScenes"] as? Bool, false)
    }

    func test_infoPlistKeepsPortraitOnlyOrientations() throws {
        let plist = try loadAppInfoPlist()
        let orientations = try XCTUnwrap(plist["UISupportedInterfaceOrientations"] as? [String])
        XCTAssertEqual(orientations, ["UIInterfaceOrientationPortrait"])
    }

    func test_infoPlistDeclaresExemptEncryption() throws {
        let plist = try loadAppInfoPlist()
        XCTAssertEqual(
            plist["ITSAppUsesNonExemptEncryption"] as? Bool,
            false,
            "ITSAppUsesNonExemptEncryption must stay false so App Store Connect skips manual export compliance prompts."
        )
    }

    func test_infoPlistDeclaresPhotoLibraryAddUsageDescription() throws {
        let plist = try loadAppInfoPlist()
        let description = try XCTUnwrap(plist["NSPhotoLibraryAddUsageDescription"] as? String)
        XCTAssertFalse(
            description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "NSPhotoLibraryAddUsageDescription is required when ImagePreviewView ShareLink saves images to Photos."
        )
    }

    /// The tests above read the source file. This one reads the plist of the built app.
    func test_builtAppKeepsEverySourceInfoPlistKey() throws {
        try XCTSkipUnless(Bundle.main.bundlePath.hasSuffix(".app"), "Needs the app as the test host")
        let builtKeys = try XCTUnwrap(Bundle.main.infoDictionary).keys
        let missingKeys = Set(try loadAppInfoPlist().keys).subtracting(builtKeys)
        XCTAssertEqual(missingKeys, [])
    }
}
