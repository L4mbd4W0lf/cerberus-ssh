import Foundation
import CerberusModels

/// Where session recordings live and how they are listed, deleted and expired:
/// `~/Library/Application Support/CerberusSSH/Logs/<hostID>/<timestamp>.clog`. The directory and
/// extension keep their original names so existing recordings remain discoverable.
///
/// Recordings are never synced and never part of a vault export; they stay on this Mac, sealed with
/// a key that only this Mac's Keychain holds.
public struct RecordingStore: Sendable {
    public struct Entry: Equatable, Sendable, Identifiable {
        public var url: URL
        public var hostID: UUID?
        public var modified: Date
        public var size: Int
        public var id: URL { url }
    }

    public let baseDirectory: URL

    public init(baseDirectory: URL = RecordingStore.defaultDirectory) {
        self.baseDirectory = baseDirectory
    }

    public static var defaultDirectory: URL {
        URL.applicationSupportDirectory
            .appendingPathComponent("CerberusSSH", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
    }

    /// A fresh path for a new session with `hostID`, named by its start time.
    public func newRecordingURL(hostID: UUID, at date: Date = Date()) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: date)
        var url = baseDirectory.appendingPathComponent(hostID.uuidString, isDirectory: true)
            .appendingPathComponent("\(stamp).clog")
        // Two sessions in the same second must not overwrite each other.
        var counter = 1
        while FileManager.default.fileExists(atPath: url.path) {
            url = url.deletingLastPathComponent().appendingPathComponent("\(stamp)-\(counter).clog")
            counter += 1
        }
        return url
    }

    /// Every recording, newest first.
    public func entries() -> [Entry] {
        guard let hostFolders = try? FileManager.default.contentsOfDirectory(
            at: baseDirectory, includingPropertiesForKeys: nil
        ) else { return [] }

        var result: [Entry] = []
        for folder in hostFolders {
            let hostID = UUID(uuidString: folder.lastPathComponent)
            let files = (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]
            )) ?? []
            for file in files where file.pathExtension == "clog" {
                let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                result.append(Entry(
                    url: file, hostID: hostID,
                    modified: values?.contentModificationDate ?? .distantPast,
                    size: values?.fileSize ?? 0
                ))
            }
        }
        return result.sorted { $0.modified > $1.modified }
    }

    public var totalBytes: Int { entries().reduce(0) { $0 + $1.size } }

    public func delete(_ entry: Entry) {
        removeRecording(entry.url)
        removeEmptyFolder(entry.url.deletingLastPathComponent())
    }

    /// "Delete all recordings".
    @discardableResult
    public func deleteAll() -> Int {
        let all = entries()
        for entry in all { removeRecording(entry.url) }
        removeRecording(baseDirectory)
        return all.count
    }

    /// Applies the retention settings. `maxAgeDays` 0 keeps recordings forever, `maxMegabytes` 0 has no cap.
    @discardableResult
    public func enforceRetention(maxAgeDays: Int, maxMegabytes: Int, now: Date = Date()) -> Int {
        let all = entries()
        let doomed = Set(RecordingRetention.expired(
            all.map { RecordingRetention.Entry(id: $0.url.path, modified: $0.modified, size: $0.size) },
            now: now, maxAgeDays: maxAgeDays, maxTotalBytes: maxMegabytes * 1_048_576
        ))
        var removed = 0
        for entry in all where doomed.contains(entry.url.path) {
            delete(entry)
            removed += 1
        }
        return removed
    }

    private func removeEmptyFolder(_ folder: URL) {
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        if remaining.isEmpty { removeRecording(folder) }
    }
}

private func removeRecording(_ url: URL) {
    do { try FileManager.default.removeItem(at: url) } catch {
        CerberusLog.error("recordings", "could not delete \(url.lastPathComponent)", error)
    }
}
