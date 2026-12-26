import AdoktlKit
import Compression
import Foundation

private final class DownloadResult {
    let done = DispatchSemaphore(value: 0)
    var file: URL?

    func fetch(url: URL, headers: [String: String] = [:], progress: PackProgress? = nil) -> URL? {
        guard !Thread.isMainThread, url.scheme?.lowercased() == "https" else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.allHTTPHeaderFields = headers
        let limit: Int64 = progress == nil ? 4 << 20 : 512 << 20
        let task = URLSession.shared.downloadTask(with: request) { location, response, error in
            defer { self.done.signal() }
            guard error == nil, let location = location, let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode), http.url?.scheme == "https" else { return }
            guard let length = try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  Int64(length) <= limit else { return }
            let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            do {
                try FileManager.default.moveItem(at: location, to: target)
                self.file = target
            } catch {
                NSLog("ADOKTL: %@", error.localizedDescription)
            }
        }
        task.resume()
        while done.wait(timeout: .now() + 0.2) == .timedOut {
            if task.countOfBytesReceived > limit ||
                progress?.update(received: task.countOfBytesReceived, total: task.countOfBytesExpectedToReceive) == false {
                task.cancel()
            }
        }
        return file
    }
}

// The shared TAR extractor consumes this stream on the resource controller's worker.
private final class XzReader: NSObject, PackInput {
    private let input: FileHandle
    private let filter: InputFilter<Data>
    private let temporary: URL?
    private var produced = 0

    init(url: URL, temporary: Bool) throws {
        let handle = try FileHandle(forReadingFrom: url)
        guard try handle.read(upToCount: 6) == Data([0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00]) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try handle.seek(toOffset: 0)
        input = handle
        self.temporary = temporary ? url : nil
        filter = try InputFilter(.decompress, using: .lzma) { length in
            try handle.read(upToCount: length)
        }
        super.init()
    }

    func chunk(length: Int32) -> Data? {
        do {
            let data = try filter.readData(ofLength: Int(length)) ?? Data()
            produced += data.count
            return produced <= (2 << 30) ? data : nil
        } catch {
            NSLog("ADOKTL resource stream: %@", error.localizedDescription)
            return nil
        }
    }

    func closeStream() {
        try? input.close()
        if let temporary = temporary { try? FileManager.default.removeItem(at: temporary) }
    }
}

extension MetalRenderer {
    func getText(url: String, headers: [String: String]) -> String? {
        guard let endpoint = URL(string: url),
              let file = DownloadResult().fetch(url: endpoint, headers: headers) else { return nil }
        defer { try? FileManager.default.removeItem(at: file) }
        return try? String(contentsOf: file, encoding: .utf8)
    }

    func openPack(source: String, progress: PackProgress) -> PackInput? {
        let file: URL
        let downloaded = source.lowercased().hasPrefix("https://")
        if downloaded {
            guard let url = URL(string: source), let fetched = DownloadResult().fetch(url: url, progress: progress)
            else { return nil }
            file = fetched
        } else {
            guard source.hasPrefix("/") else { return nil }
            file = URL(fileURLWithPath: source)
        }
        do {
            return try XzReader(url: file, temporary: downloaded)
        } catch {
            if downloaded { try? FileManager.default.removeItem(at: file) }
            NSLog("ADOKTL resource archive: %@", error.localizedDescription)
            return nil
        }
    }
}
