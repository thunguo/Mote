import Foundation
import MoteFFIBindings

/// Native Mac File System browser & preview provider for Mote's mobile "Files" tab.
public enum FileSystemService {
    public static func listDirectory(path: String) -> FfiSemanticEvent {
        let resolved: String
        if path.isEmpty || path == "~" {
            resolved = NSHomeDirectory()
        } else {
            resolved = (path as NSString).expandingTildeInPath
        }
        let url = URL(fileURLWithPath: resolved)
        let parent = (resolved == "/" || resolved.isEmpty) ? "" : url.deletingLastPathComponent().path

        do {
            let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
            let contents = try FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]
            )
            var entries: [FfiFileEntry] = contents.compactMap { item in
                guard let vals = try? item.resourceValues(forKeys: Set(keys)) else { return nil }
                return FfiFileEntry(
                    name: item.lastPathComponent,
                    path: item.path,
                    isDir: vals.isDirectory ?? false,
                    sizeBytes: UInt64(vals.fileSize ?? 0),
                    modifiedUnix: UInt64(vals.contentModificationDate?.timeIntervalSince1970 ?? 0)
                )
            }
            entries.sort { a, b in
                if a.isDir != b.isDir { return a.isDir && !b.isDir }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
            return .fileListResponse(
                path: resolved,
                parentPath: parent,
                entries: Array(entries.prefix(250)),
                error: ""
            )
        } catch {
            return .fileListResponse(
                path: resolved,
                parentPath: parent,
                entries: [],
                error: error.localizedDescription
            )
        }
    }

    public static func previewFile(path: String, maxBytes: UInt32) -> FfiSemanticEvent {
        let resolved = (path as NSString).expandingTildeInPath
        let cap = Int(max(4096, min(maxBytes == 0 ? 131_072 : maxBytes, 1_500_000)))
        let ext = URL(fileURLWithPath: resolved).pathExtension.lowercased()
        let mime: String = switch ext {
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "webp": "image/webp"
        case "gif": "image/gif"
        case "json": "application/json"
        case "md": "text/markdown"
        default: "text/plain"
        }

        do {
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: resolved))
            defer { try? handle.close() }
            let data = try handle.read(upToCount: cap + 1) ?? Data()
            let truncated = data.count > cap
            let slice = truncated ? data.prefix(cap) : data
            return .filePreviewResponse(
                path: resolved,
                mimeType: mime,
                content: Data(slice),
                truncated: truncated,
                error: ""
            )
        } catch {
            return .filePreviewResponse(
                path: resolved,
                mimeType: mime,
                content: Data(),
                truncated: false,
                error: error.localizedDescription
            )
        }
    }
}
