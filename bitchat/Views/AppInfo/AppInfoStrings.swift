import SwiftUI

extension AppInfoView {
    enum Strings {
        static let appName = String(localized: "app_info.app_name")
        static let tagline = String(localized: "app_info.tagline")
        static let appearanceTitle = String(localized: "app_info.appearance.title")

        /// New keys carry their English copy inline (defaultValue) until the
        /// i18n pass lands them in the catalog; moved keys keep their homes.
        enum Settings {
            static let tabPickerLabel = String(localized: "app_info.tab.picker_label", defaultValue: "View", comment: "Accessibility label for the segmented control switching between the settings and info panes of the app info sheet")
            static let tabSettings = String(localized: "app_info.tab.settings", defaultValue: "Settings", comment: "Segmented control label for the settings pane of the app info sheet")
            static let tabInfo = String(localized: "app_info.tab.info", defaultValue: "Info", comment: "Segmented control label for the info pane of the app info sheet")

            static let languagePickerLabel = String(localized: "app_info.settings.language.picker_label", defaultValue: "App Language", comment: "Label of the app language picker row in settings")
            static let languageSystem = String(localized: "app_info.settings.language.system", defaultValue: "System Default", comment: "Menu option that clears the in-app language override so the app follows the device language")
            static let languageRestartNote = String(localized: "app_info.settings.language.restart_note", defaultValue: "Restart bitchat to apply the new language.", comment: "Caption shown after the user picks a different app language; the change takes effect on next launch")

            static let bridgeTitle = String(localized: "app_info.settings.bridge.title", defaultValue: "Mesh Bridge", comment: "Title of the mesh bridge toggle in settings")
            static let bridgeSubtitle = String(localized: "app_info.settings.bridge.subtitle", defaultValue: "Joins nearby mesh islands over the internet: what you say in Nearby also reaches people in your area beyond radio range, marked with the network glyph. While you have internet, your device also carries bridge and place traffic for nearby phones without it.", comment: "Subtitle explaining what the mesh bridge toggle does")
            static func bridgeCell(_ cell: String) -> String {
                String(
                    format: String(localized: "app_info.settings.bridge.cell", defaultValue: "Rendezvous cell: %@", comment: "Caption under the mesh bridge toggle showing the geohash cell the bridge is meeting on"),
                    locale: .current,
                    cell
                )
            }
            /// The cell caption plus how many people are across the bridge.
            /// The count is a plural substitution, so "1 person" and "2 people"
            /// are separate translations.
            static func bridgeCell(_ cell: String, people: Int) -> String {
                String(
                    format: String(
                        localized: "app_info.settings.bridge.cell_people",
                        defaultValue: "Rendezvous cell: %1$@ · %2$#@people@",
                        comment: "Caption under the mesh bridge toggle: the rendezvous cell and a plural count of people across the bridge"
                    ),
                    locale: .current,
                    cell,
                    people
                )
            }
            static let bridgeNoCell = String(localized: "app_info.settings.bridge.no_cell", defaultValue: "No rendezvous cell yet — needs location access or a nearby bridge peer.", comment: "Caption under the mesh bridge toggle when the bridge is on but has no geohash cell to meet on")

            // Moved from LocationChannelsSheet; keys unchanged. (The former
            // internet-gateway toggle is gone: the bridge switch drives all
            // internet sharing, including geohash-channel gatewaying.)
            static let torTitle = String(localized: "location_channels.tor.title")
            // Replaces `location_channels.tor.subtitle`, which described the
            // setting as location-channels-only. It covers private messages and
            // relay-directory refreshes too, and said nothing about the cost of
            // switching it off.
            static let torSubtitle = String(localized: "app_info.settings.tor.subtitle", defaultValue: "Sends internet traffic through Tor so relay operators see Tor's address instead of yours. Covers Places and private messages delivered over the internet.", comment: "Subtitle for the tor routing toggle in settings, explaining what it covers")
            static let torOffWarning = String(localized: "app_info.settings.tor.off_warning", defaultValue: "Tor is off: relays you connect to can see your IP address, including relays carrying your private messages.", comment: "Warning shown under the tor toggle while tor is switched off, stating that relay operators can see the device IP address")
            static let torDisableConfirmTitle = String(localized: "app_info.settings.tor.disable_confirm_title", defaultValue: "Disable Tor Routing?", comment: "Confirmation dialog title when explicitly turning Tor off in settings")
            static let torDisableConfirmMessage = String(localized: "app_info.settings.tor.disable_confirm_message", defaultValue: "Without Tor, Nostr relays you connect to can see your IP address and approximate location, including relays carrying your private messages and Places.", comment: "Confirmation dialog message explaining the privacy cost of disabling Tor")
            static let torDisableConfirmAction = String(localized: "app_info.settings.tor.disable_confirm_action", defaultValue: "Disable Tor", comment: "Destructive button confirming the user wants to disable Tor routing")
            static let torDisableConfirmCancel = String(localized: "app_info.settings.tor.disable_confirm_cancel", defaultValue: "Keep Tor On", comment: "Cancel button keeping Tor routing enabled")
            static let stealthAlwaysOnNote = String(localized: "app_info.settings.stealth.always_on", defaultValue: "Always on in Stealth Mode.", comment: "Caption shown under settings forced ON while Stealth Mode is active")
            static let stealthAutomaticallyOffNote = String(localized: "app_info.settings.stealth.auto_off", defaultValue: "Automatically off in Stealth Mode.", comment: "Caption shown under settings forced OFF while Stealth Mode is active")

            static let relaysTitle = String(localized: "app_info.settings.relays.title", defaultValue: "Private Message Relays", comment: "Title of the relay list editor in settings")
            static let relaysSubtitle = String(localized: "app_info.settings.relays.subtitle", defaultValue: "When the mesh can't reach someone, private messages travel through these relays. Built-in relays are well-known addresses that a network filter can block, so you can add your own.", comment: "Subtitle explaining what the relay list is for and why someone would add a relay")
            static let relayBuiltIn = String(localized: "app_info.settings.relays.built_in", defaultValue: "Built in", comment: "Label marking a relay as one of the built-in relays, which cannot be removed")
            static let relayPlaceholder = String(localized: "app_info.settings.relays.placeholder", defaultValue: "wss://relay.example.com", comment: "Placeholder text in the field for adding a relay address")
            static let relayAdd = String(localized: "app_info.settings.relays.add", defaultValue: "Add", comment: "Button that adds the typed relay address to the list")
            static let relayRemove = String(localized: "app_info.settings.relays.remove", defaultValue: "Remove relay", comment: "Accessibility label for the button that removes an added relay")

            static func relayError(_ failure: NostrRelaySettings.AddFailure) -> String {
                switch failure {
                case .malformed:
                    return String(localized: "app_info.settings.relays.error.malformed", defaultValue: "That doesn't look like a relay address. Try wss://host.", comment: "Error shown when a typed relay address cannot be parsed")
                case .alreadyPresent:
                    return String(localized: "app_info.settings.relays.error.duplicate", defaultValue: "That relay is already in the list.", comment: "Error shown when the typed relay address is already in the list")
                case .limitReached:
                    return String(
                        format: String(localized: "app_info.settings.relays.error.limit", defaultValue: "You can add up to %d relays.", comment: "Error shown when the relay list is already at its maximum size; %d is that maximum"),
                        locale: .current,
                        NostrRelaySettings.maxCustomRelays
                    )
                }
            }
            static let toggleOn = String(localized: "common.toggle.on")
            static let toggleOff = String(localized: "common.toggle.off")

            static let publicChatsTitle = String(localized: "app_info.settings.public_chats.title", defaultValue: "PUBLIC CHATS", comment: "Section header (uppercase) for settings about public chats, such as the spam filter")
            static let spamFilterTitle = String(localized: "app_info.settings.spam_filter.title", defaultValue: "Spam Filter", comment: "Title of the setting that hides spam in public mesh and location channels")
            static let spamFilterSubtitle = String(localized: "app_info.settings.spam_filter.subtitle", defaultValue: "Hides public messages from people who post too fast, repeat themselves, or flood links. Private messages are never filtered. On by default.", comment: "Subtitle explaining what the spam filter hides and that private messages are never filtered")
            static let blockedWordsTitle = String(localized: "app_info.settings.blocked_words.title", defaultValue: "Blocked Words", comment: "Title of the list of words that hide a public message, and label of the field that adds a word")
            static let blockedWordsSubtitle = String(localized: "app_info.settings.blocked_words.subtitle", defaultValue: "Hides new public messages that contain any of these words, no matter who sends them.", comment: "Subtitle explaining what the blocked words list does")
            static let blockedWordDelete = String(localized: "board.action.delete", defaultValue: "Delete", comment: "Accessibility label for the button that deletes a blocked word")

            static let hidePreviewsTitle = String(localized: "app_info.settings.hide_previews.title", defaultValue: "Hide Message Previews", comment: "Title of the setting that keeps message text, sender names, and geohashes out of lock-screen notifications")
            static let hidePreviewsSubtitle = String(localized: "app_info.settings.hide_previews.subtitle", defaultValue: "Notifications say something arrived without showing the message, sender, or place. Anyone holding your locked phone learns nothing from the lock screen. On by default.", comment: "Subtitle explaining what hiding notification message previews does")
            static let ramOnlyAlwaysOnNote = String(localized: "app_info.settings.ram_only.always_on", defaultValue: "Always on while chat history is off.", comment: "Caption shown under privacy settings forced on because local chat history is disabled")
            #if os(iOS)
            static let hideAppSwitcherTitle = String(localized: "app_info.settings.hide_app_switcher.title", defaultValue: "Hide Screen in App Switcher", comment: "Title of the iOS setting that covers the screen with a placeholder when backgrounded")
            static let hideAppSwitcherSubtitle = String(localized: "app_info.settings.hide_app_switcher.subtitle", defaultValue: "Covers the screen when you leave bitchat so iOS doesn't save a snapshot of your open chat. On by default; always on in Stealth Mode or when chat history is off. RAM-only chats stay covered even when this setting is off.", comment: "Subtitle explaining what hiding the screen in the iOS app switcher does")
            #endif

            static let dangerTitle = String(localized: "app_info.settings.danger.title", defaultValue: "DANGER ZONE", comment: "Section header (uppercase) for destructive actions in settings")
            static let panicButton = String(localized: "app_info.settings.danger.panic_button", defaultValue: "Panic Wipe", comment: "Button in the settings danger zone that erases all local data after confirmation")
            static let panicNote = String(localized: "app_info.settings.danger.panic_note", defaultValue: "Erases all messages, keys, and identity from this device.", comment: "Caption under the panic wipe button explaining what it does")
            static let panicConfirmTitle = String(localized: "app_info.settings.danger.panic_confirm_title", defaultValue: "Wipe All Data?", comment: "Title of the confirmation dialog before a panic wipe")
            static let panicConfirmAction = String(localized: "app_info.settings.danger.panic_confirm_action", defaultValue: "Wipe Everything", comment: "Destructive confirmation button that performs the panic wipe")
        }

        enum Features {
            static let encryption = AppInfoFeatureInfo(
                icon: "lock.shield",
                title: "app_info.features.encryption.title",
                description: "app_info.features.encryption.description"
            )
        }

        enum Legend {
            static let title = String(localized: "app_info.legend.title")
            /// Every glyph the peer lists and headers use, in one place —
            /// nothing else in the app defines them. A nil color renders in
            /// the theme's primary text color.
            static let items: [(icon: String, color: Color?, text: String)] = [
                ("antenna.radiowaves.left.and.right", nil, String(localized: "app_info.legend.mesh_connected")),
                ("point.3.filled.connected.trianglepath.dotted", nil, String(localized: "app_info.legend.mesh_relayed")),
                ("globe", nil, String(localized: "app_info.legend.nostr")),
                ("network", Color.cyan, String(localized: "app_info.legend.bridged", defaultValue: "message arrived across a mesh bridge", comment: "Symbols legend entry for the cyan network glyph shown on messages carried across a mesh bridge")),
                ("antenna.radiowaves.left.and.right.slash", nil, String(localized: "app_info.legend.offline")),
                ("mappin.and.ellipse", nil, String(localized: "app_info.legend.location_nearby")),
                ("face.dashed", nil, String(localized: "app_info.legend.teleported")),
                ("lock.fill", nil, String(localized: "app_info.legend.encrypted")),
                ("lock.slash", nil, String(localized: "app_info.legend.encryption_failed")),
                ("checkmark.seal.fill", nil, String(localized: "app_info.legend.verified")),
                ("circle.fill", Color.orange, String(localized: "app_info.legend.unread")),
                ("nosign", nil, String(localized: "app_info.legend.blocked"))
            ]
        }

        enum Voice {
            static let title = String(localized: "app_info.voice.title")
            // The live-voice title/description keys are referenced inline at
            // the toggle (they ride the shared settingToggle now).
        }

        enum Network {
            static let topology = AppInfoFeatureInfo(
                icon: "point.3.connected.trianglepath.dotted",
                title: "app_info.network.topology.title",
                description: "app_info.network.topology.description"
            )
        }

        enum Privacy {
            static let title = String(localized: "app_info.privacy.title")
            static let noTracking = AppInfoFeatureInfo(
                icon: "eye.slash",
                title: "app_info.privacy.no_tracking.title",
                description: "app_info.privacy.no_tracking.description"
            )
            static let panic = AppInfoFeatureInfo(
                icon: "hand.raised.fill",
                title: "app_info.privacy.panic.title",
                description: "app_info.privacy.panic.description"
            )
        }

    }
}
