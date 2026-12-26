import AdoktlKit
import Compression
import Foundation
import zlib

func chartText(_ data: Data) -> String? {
    if data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) {
        return String(data: data, encoding: .utf16)
    }
    return String(data: data, encoding: .utf8)
}

// Resolve files inside the ZIP without extracting provider-controlled paths onto disk.
final class ChartZip: NSObject, ChartFolder {
    private struct Entry {
        let offset: Int
        let method: Int
        let compressed: Int
        let size: Int
        let checksum: UInt32

        func read(_ data: Data) -> Data? {
            guard offset + 30 <= data.count, data.number(offset, 4) == 0x04034b50,
                  data.number(offset + 8, 2) == method else { return nil }
            let start = offset + 30 + data.number(offset + 26, 2) + data.number(offset + 28, 2)
            guard start + compressed <= data.count, compressed > 0, size > 0, size <= 128 << 20 else { return nil }
            let result: Data
            switch method {
            case 0:
                guard compressed == size else { return nil }
                result = data.subdata(in: start..<(start + size))
            case 8:
                // One extra byte distinguishes an exact fit from a truncated output buffer.
                var output = Data(count: size + 1)
                let written = output.withUnsafeMutableBytes { dest in
                    data.withUnsafeBytes { src in
                        compression_decode_buffer(dest.bindMemory(to: UInt8.self).baseAddress!, size + 1,
                            src.bindMemory(to: UInt8.self).baseAddress!.advanced(by: start), compressed,
                            nil, COMPRESSION_ZLIB)
                    }
                }
                guard written == size else { return nil }
                output.removeLast()
                result = output
            default: return nil
            }
            let crc = result.withUnsafeBytes { bytes in
                crc32(0, bytes.bindMemory(to: UInt8.self).baseAddress, UInt32(size))
            }
            return UInt32(truncatingIfNeeded: crc) == checksum ? result : nil
        }
    }

    private let file: String
    private let provider: ChartFolder
    private let prefix: String
    private let entries: [String: Entry]

    private init(file: String, provider: ChartFolder, prefix: String, entries: [String: Entry]) {
        self.file = file
        self.provider = provider
        self.prefix = prefix
        self.entries = entries
    }

    private func lookup(_ path: String) -> Entry? {
        if let exact = entries[path] { return exact }
        let normalized = path.precomposedStringWithCanonicalMapping.lowercased()
        return entries.first { $0.key.precomposedStringWithCanonicalMapping.lowercased() == normalized }?.value
    }

    private func unpack(_ entry: Entry) -> Data? {
        guard let bytes = provider.readAsset(relativePath: file) else { return nil }
        return entry.read(bytes)
    }

    private func resolve(_ relativePath: String) -> Entry? {
        let name = relativePath.replacingOccurrences(of: "\\", with: "/")
        guard !name.isEmpty, !name.hasPrefix("/"), !name.contains(":"), !name.contains("\0") else { return nil }
        // A chart in a subdirectory may reference assets in a sibling inside the ZIP.
        var parts = prefix.split(separator: "/")
        for part in name.split(separator: "/") where part != "." {
            if part == ".." {
                guard !parts.isEmpty else { return nil }
                parts.removeLast()
            } else {
                parts.append(part)
            }
        }
        if let entry = lookup(parts.joined(separator: "/")) { return entry }
        guard let path = Self.relative(name) else { return nil }
        if let entry = lookup(path) { return entry }
        let suffix = "/" + path.lowercased()
        let matches = entries.filter { $0.key.lowercased().hasSuffix(suffix) }
        return matches.count == 1 ? matches.first?.value : nil
    }

    func readAsset(relativePath: String) -> Data? {
        guard let entry = resolve(relativePath) else { return nil }
        return unpack(entry)
    }

    func readSong(filename: String, title: String) -> Data? {
        if let exact = readAsset(relativePath: filename) { return exact }
        let audio = entries.keys.filter { key in
            ["ogg", "mp3", "m4a", "wav", "aac", "flac", "caf"].contains((key as NSString).pathExtension.lowercased())
        }
        let name = (filename.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
        let local = audio.filter { ($0 as NSString).deletingLastPathComponent == String(prefix.dropLast()) }
        let matches = audio.filter { !name.isEmpty && ($0 as NSString).lastPathComponent.caseInsensitiveCompare(name) == .orderedSame }
        let byTitle = local.filter {
            (($0 as NSString).lastPathComponent as NSString).deletingPathExtension.caseInsensitiveCompare(title) == .orderedSame
        }
        for candidates in [matches, byTitle, local, audio] where candidates.count == 1 {
            if let entry = entries[candidates[0]] { return unpack(entry) }
        }
        return nil
    }

    private static func relative(_ name: String) -> String? {
        let path = name.replacingOccurrences(of: "\\", with: "/")
        guard !path.hasPrefix("/"), !path.contains(":"), !path.contains("\0") else { return nil }
        let parts = path.split(separator: "/").filter { $0 != "." }
        guard !parts.isEmpty, !parts.contains("..") else { return nil }
        return parts.joined(separator: "/")
    }

    static func scan(data: Data, file: URL, title: String, provider: ChartFolder, receiver: LevelReceiver) {
        guard data.count >= 22,
              let end = stride(from: data.count - 22, through: max(0, data.count - 65557), by: -1)
                .first(where: { data.number($0, 4) == 0x06054b50 && $0 + 22 + data.number($0 + 20, 2) == data.count }),
              data.number(end + 4, 4) == 0 else { return }
        let count = data.number(end + 10, 2)
        var cursor = data.number(end + 16, 4)
        guard count < 65535, cursor + data.number(end + 12, 4) == end else { return }
        var entries = [String: Entry]()
        for _ in 0..<count {
            guard cursor + 46 <= end, data.number(cursor, 4) == 0x02014b50 else { return }
            let nameStart = cursor + 46
            let nameEnd = nameStart + data.number(cursor + 28, 2)
            let next = nameEnd + data.number(cursor + 30, 2) + data.number(cursor + 32, 2)
            guard next <= end else { return }
            defer { cursor = next }
            let flags = data.number(cursor + 8, 2)
            guard flags & 1 == 0, let raw = String(data: data[nameStart..<nameEnd], encoding: .utf8),
                  !raw.hasSuffix("/"), let path = relative(raw) else { continue }
            entries[path] = Entry(offset: data.number(cursor + 42, 4), method: data.number(cursor + 10, 2),
                                  compressed: data.number(cursor + 20, 4), size: data.number(cursor + 24, 4),
                                  checksum: UInt32(data.number(cursor + 16, 4)))
        }
        guard cursor == end else { return }
        let key = file.absoluteString + "!/"
        var chartBytes = 0
        for (name, entry) in entries where name.lowercased().hasSuffix(".adofai") {
            chartBytes += entry.size
            guard chartBytes <= 64 << 20 else { return }
            guard entry.size <= 32 << 20, let bytes = entry.read(data),
                  let json = chartText(bytes) else { continue }
            let prefix = name.lastIndex(of: "/").map { String(name[...$0]) } ?? ""
            let folder = ChartZip(file: file.lastPathComponent, provider: provider, prefix: prefix, entries: entries)
            receiver.add(json: json, title: title + "/" + name, directory: key + prefix,
                         path: key + name, folder: folder)
        }
    }
}

private extension Data {
    // Each caller checks that the containing ZIP record is fully in bounds.
    func number(_ offset: Int, _ length: Int) -> Int {
        var value = 0
        for i in 0..<length { value |= Int(self[startIndex + offset + i]) << (8 * i) }
        return value
    }
}
