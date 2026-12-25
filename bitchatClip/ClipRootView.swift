//
// ClipRootView.swift
// bitchatClip
//
// Minimal, jargon-free BLE onboarding UI for the BitChat App Clip:
//   1. Pick a name & join
//   2. Nearby chat + private 1:1 DMs
//   3. One-tap SKOverlay to get the full app
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CoreBluetooth
import StoreKit
import SwiftUI
import UIKit

struct ClipRootView: View {
    @Bindable var engine: ClipBLEMeshEngine
    @State private var showAppStoreOverlay = false
    @State private var showPeersSheet = false
    @State private var selectedDMPeer: ClipMeshPeer?

    var body: some View {
        Group {
            if engine.isStarted {
                ClipMeshChatView(
                    engine: engine,
                    showPeersSheet: $showPeersSheet,
                    onGetApp: {
                        engine.stageHandoffNow()
                        showAppStoreOverlay = true
                    },
                    onSelectPeer: { peer in
                        engine.activePrivatePeerID = peer.peerID
                        engine.ensureNoiseHandshake(with: peer.peerID)
                        selectedDMPeer = peer
                    }
                )
            } else {
                ClipJoinView(engine: engine)
            }
        }
        .sheet(isPresented: $showPeersSheet) {
            ClipPeersSheet(
                engine: engine,
                onSelectPeer: { peer in
                    showPeersSheet = false
                    engine.activePrivatePeerID = peer.peerID
                    engine.ensureNoiseHandshake(with: peer.peerID)
                    selectedDMPeer = peer
                },
                onGetApp: {
                    showPeersSheet = false
                    engine.stageHandoffNow()
                    showAppStoreOverlay = true
                }
            )
            .presentationDetents([.medium, .large])
        }
        .sheet(item: $selectedDMPeer, onDismiss: {
            engine.activePrivatePeerID = nil
        }) { peer in
            ClipPrivateChatView(
                engine: engine,
                peerID: peer.peerID,
                initialPeer: peer,
                onGetApp: {
                    engine.stageHandoffNow()
                    showAppStoreOverlay = true
                }
            )
        }
        .appStoreOverlay(isPresented: $showAppStoreOverlay) {
            SKOverlay.AppClipConfiguration(position: .bottom)
        }
    }
}

// MARK: - Join Screen

private struct ClipJoinView: View {
    @Bindable var engine: ClipBLEMeshEngine
    @State private var draftNickname: String = ""
    @FocusState private var nicknameFocused: Bool

    private let meshGreen = Color(red: 0.0, green: 0.78, blue: 0.32)

    var body: some View {
        VStack(spacing: 0) {
            Spacer()

            VStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(meshGreen.opacity(0.14))
                        .frame(width: 72, height: 72)
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(meshGreen)
                }

                Text("bitchat")
                    .font(.system(size: 30, weight: .bold, design: .monospaced))

                Text(engine.invocationContext.bannerTitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer().frame(height: 32)

            VStack(spacing: 14) {
                HStack(spacing: 6) {
                    Text("@")
                        .font(.system(size: 17, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                    TextField("Nickname", text: $draftNickname)
                        .font(.system(size: 17, weight: .medium, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .submitLabel(.join)
                        .focused($nicknameFocused)
                        .onSubmit { joinMesh() }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 13)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                )

                Button(action: joinMesh) {
                    Text("Join")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 15)
                        .background(meshGreen, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
            .padding(.horizontal, 24)

            Spacer()
            Spacer()
        }
        .onAppear {
            draftNickname = engine.nickname
        }
    }

    private func joinMesh() {
        nicknameFocused = false
        engine.start(withNickname: draftNickname)
    }
}

// MARK: - Nearby Chat

private struct ClipMeshChatView: View {
    @Bindable var engine: ClipBLEMeshEngine
    @Binding var showPeersSheet: Bool
    let onGetApp: () -> Void
    let onSelectPeer: (ClipMeshPeer) -> Void

    @State private var draftMessage = ""
    @FocusState private var composerFocused: Bool

    private let meshGreen = Color(red: 0.0, green: 0.78, blue: 0.32)

    private var totalUnreadDMs: Int {
        engine.unreadCountByPeer.values.reduce(0, +)
    }

    private var reactionSummary: ClipMessageInteractions.ReactionSummary {
        ClipMessageInteractions.aggregateReactions(in: engine.publicMessages)
    }

    var body: some View {
        let summary = reactionSummary
        let visible = engine.publicMessages.filter { !summary.consumedControlMessageIDs.contains($0.id) }
        VStack(spacing: 0) {
            headerBar
            Divider()

            bluetoothBannerIfNeeded
            inviterBannerIfNeeded

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if visible.isEmpty {
                            emptyMeshState
                        } else {
                            ForEach(visible) { message in
                                ClipMessageRow(
                                    message: message,
                                    reactions: summary.reactionsByMessageID[message.id] ?? [],
                                    onTapSender: {
                                        if !message.isFromSelf,
                                           let peer = engine.peers.first(where: { $0.peerID == message.senderPeerID }) {
                                            onSelectPeer(peer)
                                        }
                                    },
                                    onReact: { emoji in
                                        engine.togglePublicReaction(emoji, on: message.id)
                                    }
                                )
                                .id(message.id)
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: visible.last?.id) { _, lastID in
                    if let lastID {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }

            Divider()
            composerBar
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Text("Nearby")
                .font(.system(size: 19, weight: .bold))

            Spacer()

            Button {
                showPeersSheet = true
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(engine.connectedPeerCount > 0 ? meshGreen : Color.secondary.opacity(0.45))
                        .frame(width: 7, height: 7)
                    Text("\(engine.connectedPeerCount)")
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    Image(systemName: "person.2.fill")
                        .font(.caption)
                    if totalUnreadDMs > 0 {
                        Text("\(totalUnreadDMs)")
                            .font(.caption2.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.blue, in: Capsule())
                    }
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color(.secondarySystemBackground), in: Capsule())
            }
            .buttonStyle(.plain)

            Button(action: onGetApp) {
                Text("Get App")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(meshGreen, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var bluetoothBannerIfNeeded: some View {
        switch engine.bluetoothState {
        case .unauthorized:
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("Bluetooth is off")
                    .font(.caption)
                Spacer()
                Button("Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.12))

        case .poweredOff:
            HStack(spacing: 8) {
                Image(systemName: "antenna.radiowaves.left.and.right.slash")
                    .foregroundStyle(.orange)
                Text("Turn on Bluetooth to connect")
                    .font(.caption)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.12))

        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private var inviterBannerIfNeeded: some View {
        if engine.invocationContext.targetShortPeerID != nil {
            if let matched = engine.highlightedInviterPeer, matched.isConnected {
                Button {
                    onSelectPeer(matched)
                } label: {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(meshGreen)
                            .frame(width: 7, height: 7)
                        Text("@\(matched.nickname)")
                            .font(.caption.weight(.semibold).monospaced())
                            .foregroundStyle(.primary)
                        Spacer()
                        Text("Message")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(meshGreen)
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(meshGreen.opacity(0.1))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var emptyMeshState: some View {
        HStack(spacing: 8) {
            if engine.connectedPeerCount == 0 {
                ProgressView()
                    .controlSize(.small)
                Text("Looking for people nearby…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                Text("Say hi to people nearby.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.top, 20)
    }

    private var composerBar: some View {
        HStack(spacing: 8) {
            TextField("Message…", text: $draftMessage, axis: .vertical)
                .lineLimit(1...4)
                .font(.subheadline)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .focused($composerFocused)
                .onSubmit { send() }

            Button(action: send) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(draftMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Color.secondary.opacity(0.4) : meshGreen)
            }
            .disabled(draftMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func send() {
        let text = draftMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draftMessage = ""
        engine.sendPublicMessage(text)
    }
}

// MARK: - Message Row

private struct ClipMessageRow: View {
    let message: ClipChatMessage
    var reactions: [ClipAggregatedReaction] = []
    var onTapSender: (() -> Void)? = nil
    var onReact: ((String) -> Void)? = nil

    private let meshGreen = Color(red: 0.0, green: 0.78, blue: 0.32)

    var body: some View {
        let parsedReply = ClipMessageInteractions.parseReply(from: message.content)
        let displayBody = ClipMessageInteractions.displayBody(for: parsedReply?.body ?? message.content)

        VStack(alignment: message.isFromSelf ? .trailing : .leading, spacing: 3) {
            HStack(spacing: 6) {
                if !message.isFromSelf {
                    Button {
                        onTapSender?()
                    } label: {
                        Text("@\(message.senderNickname)")
                            .font(.caption.weight(.semibold).monospaced())
                            .foregroundStyle(meshGreen)
                    }
                    .buttonStyle(.plain)
                }
                Text(message.timestamp, style: .time)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                if message.isFromSelf && message.privatePeerID != nil {
                    Image(systemName: message.isDelivered ? "checkmark.circle.fill" : "clock")
                        .font(.caption2)
                        .foregroundStyle(message.isDelivered ? meshGreen : .secondary)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                if let parsedReply {
                    Text("@\(parsedReply.quotedSender): \(parsedReply.quotedSnippet)")
                        .font(.caption2)
                        .lineLimit(1)
                        .foregroundStyle(message.isFromSelf ? Color.white.opacity(0.8) : .secondary)
                        .padding(.leading, 6)
                        .overlay(alignment: .leading) {
                            Rectangle()
                                .fill(message.isFromSelf ? Color.white.opacity(0.55) : meshGreen.opacity(0.6))
                                .frame(width: 2)
                        }
                }
                Text(displayBody)
                    .font(.subheadline)
                    .foregroundStyle(message.isFromSelf ? .white : .primary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                message.isFromSelf ? meshGreen : Color(.secondarySystemBackground),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .contextMenu {
                if let onReact {
                    ForEach(ClipMessageInteractions.quickReactionPalette, id: \.self) { emoji in
                        Button(emoji) { onReact(emoji) }
                    }
                }
            }

            if !reactions.isEmpty {
                HStack(spacing: 5) {
                    ForEach(reactions) { reaction in
                        Button {
                            onReact?(reaction.emoji)
                        } label: {
                            HStack(spacing: 3) {
                                Text(reaction.emoji)
                                    .font(.caption)
                                if reaction.count > 1 {
                                    Text("\(reaction.count)")
                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                }
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                reaction.includesCurrentUser ? meshGreen.opacity(0.18) : Color(.secondarySystemBackground),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule()
                                    .stroke(reaction.includesCurrentUser ? meshGreen.opacity(0.6) : Color.primary.opacity(0.08), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: message.isFromSelf ? .trailing : .leading)
    }
}

// MARK: - Nearby People Sheet

private struct ClipPeersSheet: View {
    @Bindable var engine: ClipBLEMeshEngine
    let onSelectPeer: (ClipMeshPeer) -> Void
    let onGetApp: () -> Void
    @Environment(\.dismiss) private var dismiss

    private let meshGreen = Color(red: 0.0, green: 0.78, blue: 0.32)

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if engine.peers.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Looking for people nearby…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(engine.peers) { peer in
                            Button {
                                onSelectPeer(peer)
                            } label: {
                                HStack(spacing: 10) {
                                    Circle()
                                        .fill(peer.isConnected ? meshGreen : Color.secondary.opacity(0.4))
                                        .frame(width: 9, height: 9)

                                    Text("@\(peer.nickname)")
                                        .font(.subheadline.weight(.semibold).monospaced())
                                        .foregroundStyle(.primary)

                                    if peer.isNoiseEstablished {
                                        Image(systemName: "lock.fill")
                                            .font(.caption2)
                                            .foregroundStyle(meshGreen)
                                    }

                                    Spacer()

                                    if let unread = engine.unreadCountByPeer[peer.peerID], unread > 0 {
                                        Text("\(unread)")
                                            .font(.caption2.bold())
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.blue, in: Capsule())
                                    }

                                    Image(systemName: "chevron.right")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                Section {
                    Button(action: onGetApp) {
                        Label("Get full bitchat app", systemImage: "arrow.down.app.fill")
                            .foregroundStyle(meshGreen)
                    }
                }
            }
            .navigationTitle("Nearby")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Private Chat

private struct ClipPrivateChatView: View {
    @Bindable var engine: ClipBLEMeshEngine
    let peerID: PeerID
    let initialPeer: ClipMeshPeer
    let onGetApp: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""

    private let meshGreen = Color(red: 0.0, green: 0.78, blue: 0.32)

    private var peer: ClipMeshPeer {
        engine.peers.first(where: { $0.peerID == peerID }) ?? initialPeer
    }

    private var messages: [ClipChatMessage] {
        engine.privateMessagesByPeer[peerID] ?? []
    }

    private var canSend: Bool {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.utf8.count <= ClipPrivateMessagePacket.maxContentUTF8Bytes
    }

    var body: some View {
        let summary = ClipMessageInteractions.aggregateReactions(in: messages)
        let visible = messages.filter { !summary.consumedControlMessageIDs.contains($0.id) }
        NavigationStack {
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            if visible.isEmpty {
                                HStack(spacing: 6) {
                                    Image(systemName: "lock.fill")
                                        .font(.caption)
                                        .foregroundStyle(meshGreen)
                                    Text("Private chat with @\(peer.nickname)")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.top, 20)
                            } else {
                                ForEach(visible) { message in
                                    ClipMessageRow(
                                        message: message,
                                        reactions: summary.reactionsByMessageID[message.id] ?? [],
                                        onReact: { emoji in
                                            engine.togglePrivateReaction(emoji, on: message.id, with: peerID)
                                        }
                                    )
                                    .id(message.id)
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .onChange(of: visible.last?.id) { _, lastID in
                        if let lastID {
                            withAnimation(.easeOut(duration: 0.2)) {
                                proxy.scrollTo(lastID, anchor: .bottom)
                            }
                        }
                    }
                }

                Divider()

                HStack(spacing: 8) {
                    TextField("Message…", text: $draft, axis: .vertical)
                        .lineLimit(1...4)
                        .font(.subheadline)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .onSubmit { send() }

                    Button(action: send) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 30))
                            .foregroundStyle(canSend ? meshGreen : Color.secondary.opacity(0.4))
                    }
                    .disabled(!canSend)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .navigationTitle("@\(peer.nickname)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Get App", action: onGetApp)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(meshGreen)
                }
            }
        }
    }

    private func send() {
        guard canSend else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        draft = ""
        engine.sendPrivateMessage(text, to: peerID)
    }
}
