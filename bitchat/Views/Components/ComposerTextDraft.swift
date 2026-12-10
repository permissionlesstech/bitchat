//
// ComposerTextDraft.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Observation

/// Composer text owned by a screen and edited by its composer bar.
/// Only views that read `text` update while the user types.
@Observable
@MainActor
final class ComposerTextDraft {
    var text = ""
}
