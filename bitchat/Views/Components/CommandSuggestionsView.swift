//
//  CommandSuggestionsView.swift
//  bitchat
//
//  Created by Islam on 29/10/2025.
//

import SwiftUI

struct CommandSuggestionsView: View {
    @Environment(PrivateConversationModel.self) private var privateConversationModel
    @Environment(LocationChannelsModel.self) private var locationChannelsModel
    @ThemedPalette private var palette

    @Binding var messageText: String
    var selectedIndex: Int = 0

    /// The command already typed in full, once arguments have begun.
    private var typedCommandAlias: String? {
        CommandSuggestionFilter.typedCommandAlias(in: messageText)
    }

    private var filteredCommands: [CommandInfo] {
        CommandSuggestionFilter.filteredCommands(
            messageText: messageText,
            isGeoPublic: locationChannelsModel.selectedChannel.isLocation,
            isGeoDM: privateConversationModel.selectedPeerID?.isGeoDM == true
        )
    }

    var body: some View {
        let commands = filteredCommands
        // Render nothing when there are no matches: a zero-height view would
        // still receive the composer VStack's spacing and push the input row
        // off-center.
        if !commands.isEmpty {
            let isUsageReminder = typedCommandAlias != nil
            let highlightedIndex = min(max(selectedIndex, 0), commands.count - 1)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(commands.enumerated()), id: \.element.id) { index, command in
                    Button {
                        // In usage-reminder mode the row is informational; an
                        // insert here would wipe the arguments being typed.
                        guard !isUsageReminder else { return }
                        messageText = command.alias + " "
                    } label: {
                        buttonRow(for: command)
                    }
                    .buttonStyle(.plain)
                    .background(
                        !isUsageReminder && index == highlightedIndex
                            ? palette.secondary.opacity(0.15)
                            : Color.clear
                    )
                }
            }
            .themedOverlayPanel()
        }
    }
    
    private func buttonRow(for command: CommandInfo) -> some View {
        HStack {
            Text(command.alias)
                .bitchatFont(size: 11)
                .foregroundColor(palette.primary)
                .fontWeight(.medium)

            if let placeholder = command.placeholder {
                Text(placeholder)
                    .bitchatFont(size: 10)
                    .foregroundColor(palette.secondary.opacity(0.8))
            }

            Spacer()

            Text(command.description)
                .bitchatFont(size: 10)
                .foregroundColor(palette.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

@available(iOS 17, macOS 14, *)
#Preview {
    @Previewable @State var messageText: String = "/"
    let keychain = KeychainManager()
    let viewModel = ChatViewModel(
        keychain: keychain,
        idBridge: NostrIdentityBridge(),
        identityManager: SecureIdentityStateManager(keychain)
    )
    let privateConversationModel = PrivateConversationModel(
        chatViewModel: viewModel,
        conversations: viewModel.conversations
    )
    let locationChannelsModel = LocationChannelsModel()
    
    CommandSuggestionsView(messageText: $messageText)
        .environment(privateConversationModel)
        .environment(locationChannelsModel)
}
