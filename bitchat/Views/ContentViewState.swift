//
// ContentViewState.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
import BitFoundation


struct ContentRootModalPresentationState {
    var isPeopleSheetPresented = false
    var isAppInfoPresented = false
    var isFingerprintPresented = false
    var isSenderProfilePresented = false
    var isNoticesSheetPresented = false
    var isImagePreviewPresented = false
    var isPanicAlertPresented = false
    var isVoiceAlertPresented = false
    var isScreenshotPrivacyAlertPresented = false
    var isMediaPickerPresented = false
    var isOnboardingPresented = false
    var isWalkieTalkiePresented = false
    var isLegacyConsentPresented = false
    var isShareImportAlertPresented = false
    var isAuxiliarySheetPresented = false

    var hasPresentation: Bool {
        isPeopleSheetPresented
            || isAppInfoPresented
            || isFingerprintPresented
            || isSenderProfilePresented
            || isNoticesSheetPresented
            || isImagePreviewPresented
            || isPanicAlertPresented
            || isVoiceAlertPresented
            || isScreenshotPrivacyAlertPresented
            || isMediaPickerPresented
            || isOnboardingPresented
            || isWalkieTalkiePresented
            || isLegacyConsentPresented
            || isShareImportAlertPresented
            || isAuxiliarySheetPresented
    }
}

extension ContentRootModalPresentationState {
    @MainActor
    init(
        appChromeModel: AppChromeModel,
        isPeopleSheetPresented: Bool = false,
        isSenderProfilePresented: Bool = false,
        isImagePreviewPresented: Bool = false,
        isVoiceAlertPresented: Bool = false,
        isMediaPickerPresented: Bool = false,
        isOnboardingPresented: Bool = false,
        isWalkieTalkiePresented: Bool = false,
        isLegacyConsentPresented: Bool = false,
        isShareImportAlertPresented: Bool = false,
        isAuxiliarySheetPresented: Bool = false
    ) {
        self.init(
            isPeopleSheetPresented: isPeopleSheetPresented,
            isAppInfoPresented: appChromeModel.isAppInfoPresented,
            isFingerprintPresented:
                appChromeModel.showingFingerprintFor != nil,
            isSenderProfilePresented: isSenderProfilePresented,
            isNoticesSheetPresented:
                appChromeModel.isNoticesSheetPresented,
            isImagePreviewPresented: isImagePreviewPresented,
            isPanicAlertPresented: appChromeModel.panicAlert != nil,
            isVoiceAlertPresented: isVoiceAlertPresented,
            isScreenshotPrivacyAlertPresented:
                appChromeModel.showScreenshotPrivacyWarning,
            isMediaPickerPresented: isMediaPickerPresented,
            isOnboardingPresented: isOnboardingPresented,
            isWalkieTalkiePresented: isWalkieTalkiePresented,
            isLegacyConsentPresented: isLegacyConsentPresented,
            isShareImportAlertPresented: isShareImportAlertPresented,
            isAuxiliarySheetPresented: isAuxiliarySheetPresented
        )
    }
}

/// Scoped callback used by descendant modal presenters (such as timeline sender
/// profile sheets) to keep their enclosing alert boundary aware of active modals
/// without prop-drilling bindings through timeline rows.
struct ChildModalPresentationAction: Sendable {
    private let handler: @MainActor @Sendable (UUID, Bool) -> Void

    init(_ handler: @escaping @MainActor @Sendable (UUID, Bool) -> Void = { _, _ in }) {
        self.handler = handler
    }

    @MainActor
    func callAsFunction(id: UUID, isPresented: Bool) {
        handler(id, isPresented)
    }
}

extension EnvironmentValues {
    @Entry var reportChildModalPresentation = ChildModalPresentationAction()
}

enum MediaPickerMode: Equatable {
    case photoLibrary
    #if os(iOS)
    case camera
    #endif
}

extension View {
    func mediaPickerPresentation(
        mode: Binding<MediaPickerMode?>,
        isActive: Bool,
        conversationUIModel: ConversationUIModel?,
        destination: MediaDestination? = nil
    ) -> some View {
        #if os(iOS)
        let isCameraPresented = Binding<Bool>(
            get: {
                isActive
                    && mode.wrappedValue == .camera
                    && UIImagePickerController.isSourceTypeAvailable(.camera)
            },
            set: { newValue in
                if !newValue && mode.wrappedValue == .camera {
                    mode.wrappedValue = nil
                }
            }
        )
        let isPhotoLibraryPresented = Binding<Bool>(
            get: {
                guard isActive, let activeMode = mode.wrappedValue else { return false }
                switch activeMode {
                case .photoLibrary:
                    return true
                case .camera:
                    return !UIImagePickerController.isSourceTypeAvailable(.camera)
                }
            },
            set: { newValue in
                if !newValue {
                    mode.wrappedValue = nil
                }
            }
        )
        return self
            .fullScreenCover(isPresented: isCameraPresented) {
                let boundDestination = destination
                ImagePickerView(sourceType: .camera) { image in
                    mode.wrappedValue = nil
                    conversationUIModel?.processSelectedImage(image, destination: boundDestination)
                }
                .ignoresSafeArea()
            }
            .sheet(isPresented: isPhotoLibraryPresented) {
                let boundDestination = destination
                PhotoLibraryPickerView { image in
                    mode.wrappedValue = nil
                    conversationUIModel?.processSelectedImage(image, destination: boundDestination)
                }
                .ignoresSafeArea()
            }
        #else
        let isPresented = Binding<Bool>(
            get: { mode.wrappedValue != nil && isActive },
            set: { newValue in
                if !newValue {
                    mode.wrappedValue = nil
                }
            }
        )
        return sheet(isPresented: isPresented) {
            let boundDestination = destination
            MacImagePickerView { url in
                mode.wrappedValue = nil
                conversationUIModel?.processSelectedImage(from: url, destination: boundDestination)
            }
        }
        #endif
    }

    func voiceAndBluetoothAlerts(
        voiceRecordingVM: VoiceRecordingViewModel,
        appChromeModel: AppChromeModel,
        isVoiceAlertPresented: Binding<Bool>,
        isBluetoothAlertPresented: Binding<Bool>
    ) -> some View {
        self
            .alert(
                Text(String(localized: "voice.error.title", defaultValue: "recording error", comment: "Title of the voice recording error alert")),
                isPresented: isVoiceAlertPresented,
                actions: {
                    Button(String(localized: "common.ok"), role: .cancel) {}
                    if voiceRecordingVM.state == .permissionDenied {
                        Button(String(localized: "location_channels.action.open_settings")) {
                            SystemSettings.microphone.open()
                        }
                    }
                },
                message: {
                    Text(voiceRecordingVM.state.alertMessage)
                }
            )
            .alert(String(localized: "content.alert.bluetooth_required.title"), isPresented: isBluetoothAlertPresented) {
                Button(String(localized: "content.alert.bluetooth_required.settings")) {
                    // Powered-off needs the radio controls, not the privacy pane.
                    (appChromeModel.bluetoothState == .poweredOff
                        ? SystemSettings.bluetoothPower
                        : SystemSettings.bluetooth).open()
                }
                Button(String(localized: "common.ok"), role: .cancel) {}
            } message: {
                Text(appChromeModel.bluetoothAlertMessage)
            }
    }
}

/// On macOS, disables the default system focus ring on TextFields.
/// On iOS this is a no-op.
struct FocusEffectDisabledModifier: ViewModifier {
    func body(content: Content) -> some View {
        #if os(macOS)
        content.focusEffectDisabled()
        #else
        content
        #endif
    }
}

/// Disables keyboard autocorrection (and system dictionary learning) whenever
/// Stealth Mode or global RAM-only chat history is active, or when the caller
/// passes `isDisabled == true` (such as per-chat RAM-only mode or literal tokens).
struct PrivacyAutocorrectionModifier: ViewModifier {
    var isDisabled: Bool
    @State private var isPrivacyModeDisabled = PrivacyModeSettings.shouldDisableKeyboardAutocorrection()

    func body(content: Content) -> some View {
        content
            .autocorrectionDisabled(isDisabled || isPrivacyModeDisabled)
            .onReceive(NotificationCenter.default.publisher(for: PrivacyModeSettings.didChangeNotification)) { _ in
                isPrivacyModeDisabled = PrivacyModeSettings.shouldDisableKeyboardAutocorrection()
            }
            .onAppear {
                isPrivacyModeDisabled = PrivacyModeSettings.shouldDisableKeyboardAutocorrection()
            }
    }
}

extension View {
    func privacyAutocorrectionDisabled(_ isDisabled: Bool = false) -> some View {
        modifier(PrivacyAutocorrectionModifier(isDisabled: isDisabled))
    }
}


enum AppRootTab: String, Hashable {
    case chats
    case nearby
    case places
    case settings

    static let storageKey = "app.lastSelectedTab"

    static func persisted(in defaults: UserDefaults = TestEnvironment.appUserDefaults) -> AppRootTab {
        guard let raw = defaults.string(forKey: storageKey),
              let tab = AppRootTab(rawValue: raw) else {
            return .chats
        }
        return tab
    }

    static func persist(_ tab: AppRootTab, in defaults: UserDefaults = TestEnvironment.appUserDefaults) {
        defaults.set(tab.rawValue, forKey: storageKey)
    }
}
