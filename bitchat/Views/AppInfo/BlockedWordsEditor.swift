//
// BlockedWordsEditor.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

/// The list of words that hide a public message, shown under the spam filter.
struct BlockedWordsEditor: View {
    private typealias Strings = AppInfoView.Strings.Settings

    @ThemedPalette private var palette
    @State private var words = SpamFilter.shared.blockedWords
    @State private var input = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: Strings.blockedWordsTitle)
                    .bitchatFont(size: 12, weight: .semibold)
                    .foregroundColor(palette.primary)
                Text(verbatim: Strings.blockedWordsSubtitle)
                    .bitchatFont(size: 11)
                    .foregroundColor(palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ForEach(words, id: \.self) { word in
                HStack(spacing: 6) {
                    Text(verbatim: word)
                        .bitchatFont(size: 11)
                        .foregroundColor(palette.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button {
                        SpamFilterSettings.removeBlockedWord(word)
                    } label: {
                        Image(systemName: "minus.circle")
                            .foregroundColor(palette.alertRed)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Strings.blockedWordDelete)
                }
            }

            if words.count < SpamFilterSettings.maxBlockedWords {
                HStack(spacing: 6) {
                    TextField(Strings.blockedWordsTitle, text: $input)
                        .textFieldStyle(.plain)
                        .bitchatFont(size: 11)
                        .foregroundColor(palette.primary)
                        .autocorrectionDisabled(true)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .onSubmit(add)
                        .accessibilityIdentifier("bitchat.settings.blocked_words.input")
                    let addDisabled = input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    Button(action: add) {
                        Text(verbatim: Strings.relayAdd)
                            .bitchatFont(size: 11, weight: .semibold)
                            .foregroundColor(palette.accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(addDisabled)
                    .opacity(addDisabled ? 0.4 : 1.0)
                    .accessibilityIdentifier("bitchat.settings.blocked_words.add")
                }
            }
        }
        // A panic wipe clears the list from outside this view.
        .onReceive(NotificationCenter.default.publisher(for: SpamFilterSettings.blockedWordsDidChange)) { _ in
            words = SpamFilter.shared.blockedWords
        }
    }

    private func add() {
        SpamFilterSettings.addBlockedWord(input)
        input = ""
    }
}
