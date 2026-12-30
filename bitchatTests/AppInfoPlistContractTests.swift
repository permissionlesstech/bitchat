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
    private func loadPlist(at relativePath: String) throws -> [String: Any] {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let repoRoot = testFileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let plistURL = repoRoot.appendingPathComponent(relativePath)
        let data = try Data(contentsOf: plistURL)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        return try XCTUnwrap(plist as? [String: Any])
    }

    private func loadAppInfoPlist() throws -> [String: Any] {
        try loadPlist(at: "bitchat/Info.plist")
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

    func test_infoPlistOmitsInvalidBackgroundProcessingMode() throws {
        let plist = try loadAppInfoPlist()
        let modes = try XCTUnwrap(plist["UIBackgroundModes"] as? [String])
        XCTAssertFalse(
            modes.contains("background-processing"),
            "Invalid 'background-processing' UIBackgroundModes entry fails App Store validation; use 'fetch' + BGTaskSchedulerPermittedIdentifiers."
        )
    }

    func test_infoPlistDeclaresLaunchScreenStoryboard() throws {
        let plist = try loadAppInfoPlist()
        let storyboard = try XCTUnwrap(plist["UILaunchStoryboardName"] as? String)
        XCTAssertFalse(
            storyboard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "UILaunchStoryboardName must remain set to avoid iOS compatibility zoom/letterboxing (#327)."
        )
    }

    func test_infoPlistDeclaresBluetoothUsageDescriptions() throws {
        let plist = try loadAppInfoPlist()
        for key in ["NSBluetoothAlwaysUsageDescription", "NSBluetoothPeripheralUsageDescription"] {
            let value = try XCTUnwrap(plist[key] as? String, "Missing \(key) in bitchat/Info.plist")
            XCTAssertFalse(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    func test_macOSEntitlementsKeepSandboxAndBluetoothWithoutAppGroups() throws {
        let entitlements = try loadPlist(at: "bitchat/bitchat-macOS.entitlements")
        XCTAssertEqual(entitlements["com.apple.security.app-sandbox"] as? Bool, true)
        XCTAssertEqual(entitlements["com.apple.security.device.bluetooth"] as? Bool, true)
        XCTAssertEqual(entitlements["com.apple.security.network.client"] as? Bool, true)
        XCTAssertNil(
            entitlements["com.apple.security.application-groups"],
            "macOS entitlements must omit com.apple.security.application-groups with $(APP_GROUP_ID) so ad-hoc/sandboxed macOS builds do not fail (#3042)."
        )
    }

    func test_extensionInfoPlistsDeclareValidNSExtensionContracts() throws {
        let sharePlist = try loadPlist(at: "bitchatShareExtension/Info.plist")
        XCTAssertEqual(sharePlist["CFBundlePackageType"] as? String, "XPC!")
        let shareExt = try XCTUnwrap(sharePlist["NSExtension"] as? [String: Any])
        XCTAssertEqual(shareExt["NSExtensionPointIdentifier"] as? String, "com.apple.share-services")

        let nsePlist = try loadPlist(at: "bitchatNotificationServiceExtension/Info.plist")
        XCTAssertEqual(nsePlist["CFBundlePackageType"] as? String, "XPC!")
        let nseExt = try XCTUnwrap(nsePlist["NSExtension"] as? [String: Any])
        XCTAssertEqual(nseExt["NSExtensionPointIdentifier"] as? String, "com.apple.usernotifications.service")
    }
}
