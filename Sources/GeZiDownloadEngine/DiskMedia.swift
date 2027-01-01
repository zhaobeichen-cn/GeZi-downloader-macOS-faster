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
import IOKit
import IOKit.storage

/// Detects whether a destination path resides on an SSD or rotational HDD on macOS via `statfs` + IOKit.
public enum DiskMediaKind: String, Sendable {
    case ssd = "固态硬盘 (SSD)"
    case hdd = "机械硬盘 (HDD)"
    case unknown = "未知介质"
}

public enum DiskMedia {
    private static let overrideLock = NSLock()
    private static var _forcedOverride: DiskMediaKind?

    /// Optional thread-safe manual override for disk media detection (checked first in `detect(forPath:)`).
    public static var forcedOverride: DiskMediaKind? {
        get { overrideLock.withLock { _forcedOverride } }
        set { overrideLock.withLock { _forcedOverride = newValue } }
    }

    public static func detect(forPath path: String) -> DiskMediaKind {
        if let forced = forcedOverride {
            return forced
        }

        let target = existingAncestorPath(for: path)
        var fs = statfs()
        guard statfs(target, &fs) == 0 else { return .ssd }

        let mountFrom = extractCString(from: &fs.f_mntfromname)
        // e.g. "/dev/disk3s5" -> "disk3s5"
        guard mountFrom.hasPrefix("/dev/") else { return .ssd }
        let bsdName = String(mountFrom.dropFirst("/dev/".count))

        if let solidState = querySolidState(bsdName: bsdName) {
            return solidState ? .ssd : .hdd
        }
        // Strip partition suffix (disk3s5 -> disk3) and retry
        if let wholeDisk = wholeDiskBsdName(from: bsdName),
           let solidState = querySolidState(bsdName: wholeDisk) {
            return solidState ? .ssd : .hdd
        }
        return .ssd
    }

    /// Returns true if `path` should be treated as a rotational HDD (respecting `forcedOverride`).
    public static func treatsAsHdd(forPath path: String) -> Bool {
        detect(forPath: path) == .hdd
    }

    /// Returns a canonical key identifying the underlying physical disk / volume for `path`
    /// (whole-disk BSD name like `"disk3"` when available, else mount point).
    public static func physicalVolumeKey(forPath path: String) -> String {
        let target = existingAncestorPath(for: path)
        var fs = statfs()
        guard statfs(target, &fs) == 0 else { return "/" }

        let mountFrom = extractCString(from: &fs.f_mntfromname)
        if mountFrom.hasPrefix("/dev/") {
            let bsdName = String(mountFrom.dropFirst("/dev/".count))
            if let wholeFromIO = queryWholeDiskName(bsdName: bsdName), !wholeFromIO.isEmpty {
                return wholeFromIO
            }
            if let whole = wholeDiskBsdName(from: bsdName) {
                return whole
            }
            return bsdName
        }

        let mountOn = extractCString(from: &fs.f_mntonname)
        return mountOn.isEmpty ? "/" : mountOn
    }

    private static func existingAncestorPath(for path: String) -> String {
        var target = path
        let fm = FileManager.default
        while !target.isEmpty && !fm.fileExists(atPath: target) {
            let parent = (target as NSString).deletingLastPathComponent
            if parent == target { break }
            target = parent
        }
        return target.isEmpty ? "/" : target
    }

    private static func extractCString<T>(from tuple: inout T) -> String {
        withUnsafePointer(to: &tuple) { ptr -> String in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { cstr in
                String(cString: cstr)
            }
        }
    }

    private static func wholeDiskBsdName(from bsdName: String) -> String? {
        if let sRange = bsdName.range(of: #"^disk\d+"#, options: .regularExpression) {
            return String(bsdName[sRange])
        }
        return nil
    }

    private static func queryWholeDiskName(bsdName: String) -> String? {
        guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, bsdName) else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        // Walk up to parent IOMedia with Whole == true if possible
        if let parentName = IORegistryEntrySearchCFProperty(
            service,
            kIOServicePlane,
            kIOBSDNameKey as CFString,
            kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        ) as? String {
            return wholeDiskBsdName(from: parentName) ?? parentName
        }
        return nil
    }

    private static func querySolidState(bsdName: String) -> Bool? {
        guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, bsdName) else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        if let val = IORegistryEntrySearchCFProperty(
            service,
            kIOServicePlane,
            "Device Characteristics" as CFString,
            kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        ) as? [String: Any],
           let medium = val["Medium Type"] as? String {
            let lower = medium.lowercased()
            if lower.contains("solid") { return true }
            if lower.contains("rotational") { return false }
        }

        if let solid = IORegistryEntrySearchCFProperty(
            service,
            kIOServicePlane,
            "Solid State" as CFString,
            kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        ) as? Bool {
            return solid
        }
        return nil
    }
}

/// Pre-download destination volume free-space checker.
public enum DiskSpaceChecker {
    /// Returns available free space in bytes for the volume containing `path`, or `nil` if unavailable.
    public static func availableFreeSpace(forPath path: String) -> Int64? {
        var target = path
        let fm = FileManager.default
        while !target.isEmpty && !fm.fileExists(atPath: target) {
            let parent = (target as NSString).deletingLastPathComponent
            if parent == target { break }
            target = parent
        }
        if target.isEmpty { target = "/" }

        let url = URL(fileURLWithPath: target)
        if let vals = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) {
            if let important = vals.volumeAvailableCapacityForImportantUsage, important > 0 {
                return important
            }
            if let cap = vals.volumeAvailableCapacity, cap > 0 {
                return Int64(cap)
            }
        }

        var fs = statfs()
        if statfs(target, &fs) == 0 {
            let avail = UInt64(fs.f_bavail) &* UInt64(fs.f_bsize)
            return Int64(min(avail, UInt64(Int64.max)))
        }
        return nil
    }

    /// Checks whether the destination volume has at least `requiredBytes` available.
    /// If free space cannot be determined (`available == nil`), returns `ok = true` so unknown mounts aren't blocked.
    public static func checkSpace(forPath path: String, requiredBytes: Int64) -> (ok: Bool, available: Int64?, required: Int64) {
        let req = max(0, requiredBytes)
        guard req > 0 else { return (true, availableFreeSpace(forPath: path), 0) }
        guard let avail = availableFreeSpace(forPath: path) else {
            return (true, nil, req)
        }
        return (avail >= req, avail, req)
    }
}
