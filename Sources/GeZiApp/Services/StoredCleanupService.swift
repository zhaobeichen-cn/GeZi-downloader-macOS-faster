// GeZi for macOS —— 多网盘下载器 (Multi-cloud downloader for macOS)
// Copyright (C) 2026 Yi Yuan (Original GeZi-downloader for Windows)
// Copyright (C) 2026 sumomoshinqi (macOS native port)
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/agpl-3.0>.

import Foundation
import GeZiCore

/// Crash-safe temporary cloud-transfer cleanup journal (`cleanup.json`).
/// Hard invariant: if the journal fails to load on startup, NEVER overwrite the file during this session
/// so crash-recovery cleanup IDs are never lost.
public final class StoredCleanupJournal: @unchecked Sendable {
    public struct Entry: Codable, Equatable, Hashable, Sendable {
        public let panKind: PanKind
        public let storedId: String
        public let recordedAt: Date

        public init(panKind: PanKind, storedId: String, recordedAt: Date = Date()) {
            self.panKind = panKind
            self.storedId = storedId
            self.recordedAt = recordedAt
        }
    }

    private let lock = NSLock()
    private let fileURL: URL
    private var entries: [Entry] = []
    private var loadFailed: Bool = false

    public init(fileURL: URL = AppStorageDir.root.appendingPathComponent("cleanup_journal.json")) {
        self.fileURL = fileURL
        loadFromDisk()
    }

    private func loadFromDisk() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else {
            entries = []
            loadFailed = false
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            entries = try JSONDecoder().decode([Entry].self, from: data)
            loadFailed = false
        } catch {
            entries = []
            loadFailed = true
        }
    }

    private func saveLocked() {
        guard !loadFailed else { return }
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    public func noteStored(panKind: PanKind, storedId: String) {
        let sid = storedId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sid.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        if !entries.contains(where: { $0.panKind == panKind && $0.storedId == sid }) {
            entries.append(Entry(panKind: panKind, storedId: sid))
            saveLocked()
        }
    }

    public func forgetStored(panKind: PanKind, ids: [String]) {
        let idSet = Set(ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        guard !idSet.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        let before = entries.count
        entries.removeAll { $0.panKind == panKind && idSet.contains($0.storedId) }
        if entries.count != before {
            saveLocked()
        }
    }

    public func snapshot() -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    public var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries.isEmpty
    }
}
