//
// DebugLogSheetView.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

#if DEBUG
import BitLogger
import Foundation
import os.log
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// The one file that the debug log sheet shares. Clear and panic wipe delete it.
enum DebugLogExportFile {
    static let fileName = "bitchat-debug.log"

    static func write(_ text: String, in directory: URL = FileManager.default.temporaryDirectory) -> URL? {
        let url = directory.appendingPathComponent(fileName)
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// Also deletes the `bitchat-debug-<time>.log` files that earlier builds wrote.
    static func removeAll(in directory: URL = FileManager.default.temporaryDirectory) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix("bitchat-debug") && name.hasSuffix(".log") {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}

/// Debug-only untethered log viewer & exporter backed by `SecureLogger`'s
/// in-memory ring buffer. Compiled out of Release builds entirely.
@MainActor
struct DebugLogSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @ThemedPalette private var palette

    @State private var entries: [SecureLogger.LogEntry] = []
    @State private var selectedCategory: String? = nil
    @State private var filterLevel: SecureLogger.LogLevel = .debug
    @State private var searchText: String = ""
    @State private var copiedFeedback: Bool = false
    @State private var exportURL: URL? = nil
    @State private var exportTask: Task<Void, Never>? = nil

    private static let rowTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        f.timeZone = TimeZone.current
        return f
    }()

    private var filteredEntries: [SecureLogger.LogEntry] {
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { entry in
            guard entry.level >= filterLevel else { return false }
            if let selectedCategory, entry.category != selectedCategory {
                return false
            }
            if !needle.isEmpty {
                return entry.message.localizedCaseInsensitiveContains(needle)
                    || entry.category.localizedCaseInsensitiveContains(needle)
                    || entry.fileName.localizedCaseInsensitiveContains(needle)
            }
            return true
        }
    }

    var body: some View {
        let currentFiltered = filteredEntries
        VStack(spacing: 0) {
            ThemedSheetHeader(
                title: "Debug Logs",
                trailing: {
                    TopBarIconButton(
                        systemImage: "arrow.clockwise",
                        accessibilityLabel: "Refresh logs",
                        action: { reload() }
                    )
                },
                onClose: { dismiss() }
            )

            controlsBar
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

            Divider().opacity(0.35)

            if currentFiltered.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Text(verbatim: "No buffered log entries match the current filter.")
                        .bitchatFont(size: 13)
                        .foregroundColor(palette.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Text(verbatim: "Active capture level: \(SecureLogger.minimumLevel.shortLabel)")
                        .bitchatFont(size: 11)
                        .foregroundColor(palette.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(currentFiltered.reversed()) { entry in
                            logRow(entry)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
                .scrollDismissesKeyboard(.interactively)
            }

            Divider().opacity(0.35)

            footerBar(filteredCount: currentFiltered.count)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
        }
        #if os(macOS)
        .frame(minWidth: 680, minHeight: 520)
        #endif
        .themedSheetBackground()
        .onAppear { reload() }
        .onDisappear { exportTask?.cancel() }
        .onChange(of: selectedCategory) { _, _ in refreshExportFile() }
        .onChange(of: filterLevel) { _, _ in refreshExportFile() }
        .onChange(of: searchText) { _, _ in refreshExportFile() }
    }

    private var controlsBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField(text: $searchText, prompt: Text(verbatim: "Filter text…")) {
                    EmptyView()
                }
                .textFieldStyle(.plain)
                .bitchatFont(size: 12)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(palette.primary.opacity(0.06))
                .cornerRadius(6)

                Picker(selection: $filterLevel) {
                    Text(verbatim: "Debug").tag(SecureLogger.LogLevel.debug)
                    Text(verbatim: "Info").tag(SecureLogger.LogLevel.info)
                    Text(verbatim: "Warn").tag(SecureLogger.LogLevel.warning)
                    Text(verbatim: "Error").tag(SecureLogger.LogLevel.error)
                } label: {
                    Text(verbatim: "Level")
                }
                .pickerStyle(.menu)
                .labelsHidden()
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    categoryChip(label: "all", isSelected: selectedCategory == nil) {
                        selectedCategory = nil
                    }
                    ForEach(OSLog.knownCategoryNames, id: \.self) { name in
                        categoryChip(label: name, isSelected: selectedCategory == name) {
                            selectedCategory = name
                        }
                    }
                }
            }
        }
    }

    private func categoryChip(label: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: label)
                .bitchatFont(size: 11, weight: isSelected ? .semibold : .regular)
                .foregroundColor(isSelected ? palette.accent : palette.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isSelected ? palette.accent.opacity(0.16) : palette.primary.opacity(0.05))
                )
        }
        .buttonStyle(.plain)
    }

    private func logRow(_ entry: SecureLogger.LogEntry) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(verbatim: Self.rowTimeFormatter.string(from: entry.timestamp))
                    .bitchatFont(size: 10)
                    .foregroundColor(palette.secondary)
                Text(verbatim: entry.level.shortLabel)
                    .bitchatFont(size: 10, weight: .semibold)
                    .foregroundColor(color(for: entry.level))
                Text(verbatim: "[\(entry.category)]")
                    .bitchatFont(size: 10, weight: .medium)
                    .foregroundColor(palette.accent)
                Text(verbatim: "\(entry.fileName):\(entry.line)")
                    .bitchatFont(size: 10)
                    .foregroundColor(palette.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Text(verbatim: entry.message)
                .bitchatFont(size: 11)
                .foregroundColor(palette.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func footerBar(filteredCount: Int) -> some View {
        HStack(spacing: 10) {
            Text(verbatim: "\(filteredCount)/\(entries.count) lines")
                .bitchatFont(size: 11)
                .foregroundColor(palette.secondary)

            Spacer()

            Button {
                exportTask?.cancel()
                exportTask = nil
                SecureLogger.clearBuffer()
                DebugLogExportFile.removeAll()
                entries = []
                exportURL = nil
            } label: {
                Text(verbatim: "Clear")
                    .bitchatFont(size: 12)
                    .foregroundColor(palette.alertRed)
            }
            .buttonStyle(.plain)

            Button {
                copyLogsToClipboard()
            } label: {
                Text(verbatim: copiedFeedback ? "Copied" : "Copy")
                    .bitchatFont(size: 12, weight: .semibold)
                    .foregroundColor(palette.accent)
            }
            .buttonStyle(.plain)

            if let exportURL {
                ShareLink(item: exportURL) {
                    Label {
                        Text(verbatim: "Export .log")
                    } icon: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .bitchatFont(size: 12, weight: .semibold)
                    .foregroundColor(palette.accent)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func color(for level: SecureLogger.LogLevel) -> Color {
        switch level {
        case .debug: return palette.secondary
        case .info: return palette.accent
        case .warning: return .orange
        case .error, .fault: return palette.alertRed
        }
    }

    private func reload() {
        entries = SecureLogger.recentEntries(minLevel: .debug)
        refreshExportFile()
    }

    private func exportHeader() -> String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        #if os(iOS)
        let device = "\(UIDevice.current.name) (\(UIDevice.current.model))"
        #elseif os(macOS)
        let device = Host.current().localizedName ?? "macOS"
        #else
        let device = "unknown"
        #endif
        let textFilter = searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "off" : "on"
        return "# bitchat debug log | app=\(version)(\(build)) device=\(device) os=\"\(osVersion)\" filter_level=\(filterLevel.rawValue) filter_category=\(selectedCategory ?? "all") filter_text=\(textFilter)"
    }

    /// Copy and Export share exactly the lines that the list shows.
    private func renderedExportText() -> String {
        SecureLogger.exportLogText(entries: filteredEntries, header: exportHeader())
    }

    private func refreshExportFile() {
        exportTask?.cancel()
        let entriesToExport = filteredEntries
        let header = exportHeader()
        exportTask = Task {
            let writeTask = Task.detached(priority: .utility) { () -> URL? in
                let text = SecureLogger.exportLogText(entries: entriesToExport, header: header)
                guard !Task.isCancelled else { return nil }
                return DebugLogExportFile.write(text)
            }
            let writtenURL = await withTaskCancellationHandler {
                await writeTask.value
            } onCancel: {
                writeTask.cancel()
            }
            guard !Task.isCancelled else { return }
            exportURL = writtenURL
        }
    }

    private func copyLogsToClipboard() {
        ClipboardHelper.copy(renderedExportText())
        copiedFeedback = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            copiedFeedback = false
        }
    }
}
#endif
