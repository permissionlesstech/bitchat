//
// ConversationTarget.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation

/// Explicit conversation destination captured when a user action starts
/// (block/unblock, voice hold, image pick) so async hops, fold/unfold
/// transitions, or tab/channel switches never cross-route output.
enum ConversationTarget: Equatable {
    case publicChannel(ChannelID)
    case privateChat(peerID: PeerID, channel: ChannelID)

    var channel: ChannelID {
        switch self {
        case .publicChannel(let channel):
            return channel
        case .privateChat(_, let channel):
            return channel
        }
    }

    var geohash: String? {
        if case .location(let geo) = channel {
            return geo.geohash
        }
        return nil
    }
}

/// Destination bound when an image pick or voice hold begins.
enum MediaDestination: Equatable {
    case publicMesh
    case privateChat(PeerID)
    case unsupported(ChannelID)

    var targetPeer: PeerID? {
        switch self {
        case .privateChat(let peerID):
            return peerID
        case .publicMesh, .unsupported:
            return nil
        }
    }

    var allowsImages: Bool {
        switch self {
        case .publicMesh:
            return true
        case .privateChat(let peerID):
            return !peerID.isGeoDM && !peerID.isGeoChat && !peerID.isGroup
        case .unsupported:
            return false
        }
    }

    var allowsVoice: Bool {
        switch self {
        case .publicMesh:
            return true
        case .privateChat(let peerID):
            return !peerID.isGeoDM && !peerID.isGeoChat
        case .unsupported:
            return false
        }
    }

    static func from(selectedPeerID: PeerID?, activeChannel: ChannelID) -> MediaDestination {
        if let peerID = selectedPeerID {
            if peerID.isGeoDM || peerID.isGeoChat {
                return .unsupported(activeChannel)
            }
            return .privateChat(peerID)
        }
        if activeChannel == .mesh {
            return .publicMesh
        }
        return .unsupported(activeChannel)
    }
}
