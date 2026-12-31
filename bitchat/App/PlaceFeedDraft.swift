//
// PlaceFeedDraft.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Observation

/// The unsent Place Feed posts of one window, one for each place.
///
/// `ComposerDraftModel` owns it. The feed view cannot own it: SwiftUI builds
/// a new feed view when the window changes between one and two columns, and
/// when a room changes between Chat and Feed.
@Observable
@MainActor
final class PlaceFeedDraft {
    /// The parts of a post that stay together. Text that comes back without
    /// its expiry or its identity would go out in a way the user did not pick.
    private struct Post {
        var text = ""
        var expiry = PostExpiry.lastUsed(allowsPermanent: true)
        var identityMode = PostingIdentityMode.placePersona
        var attachments: [NostrProtocol.MediaAttachment] = []

        var isEmpty: Bool {
            text.trimmedOrNilIfEmpty == nil && attachments.isEmpty
        }
    }

    /// An object of its own, so that typing updates only the text field.
    let text = ComposerTextDraft()
    var expiry = PostExpiry.lastUsed(allowsPermanent: true)
    var identityMode = PostingIdentityMode.placePersona {
        didSet {
            // The upload of a photo is signed by the identity of that moment
            // (Blossom BUD-02). A post under the other identity would link both.
            if identityMode != oldValue {
                attachments.removeAll()
            }
        }
    }
    var attachments: [NostrProtocol.MediaAttachment] = []

    /// Geohash of the place whose post is shown now.
    @ObservationIgnored private(set) var place: String?
    @ObservationIgnored private var saved: [String: Post] = [:]

    private var post: Post {
        get {
            Post(text: text.text, expiry: expiry, identityMode: identityMode, attachments: attachments)
        }
        set {
            text.text = newValue.text
            expiry = newValue.expiry
            identityMode = newValue.identityMode
            // After the identity, because a new identity drops the photos.
            attachments = newValue.attachments
        }
    }

    /// Shows the post of `newPlace` and keeps the post of the place before it.
    /// A post under the public handle goes back to the place persona when the
    /// handle is off.
    func open(_ newPlace: String, isPublicHandleEnabled: Bool) {
        if newPlace != place {
            if let place {
                saved[place] = post.isEmpty ? nil : post
            }
            place = newPlace
            post = saved.removeValue(forKey: newPlace) ?? Post()
        }
        if !isPublicHandleEnabled {
            identityMode = .placePersona
        }
    }

    /// The feed left the screen. With no post to keep, the next visit starts
    /// again with the place persona and a permanent post.
    func resetIfEmpty() {
        if post.isEmpty {
            post = Post()
        }
    }

    func reset() {
        saved.removeAll()
        post = Post()
    }

    func resetForPanic() {
        reset()
        place = nil
    }
}
