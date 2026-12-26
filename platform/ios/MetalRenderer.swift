import AVFoundation
import AdoktlKit
import MetalKit
import UIKit
import UniformTypeIdentifiers

private struct ImageBinding {
    let texture: MTLTexture
    let sampler: MTLSamplerState
}

private struct BufferSlice {
    let buffer: MTLBuffer
    let offset: Int
}

private final class FrameUploads {
    private var pages = [MTLBuffer]()
    private var pageIndex = 0
    private var offset = 0

    func reset() {
        pageIndex = 0
        offset = 0
    }

    func store(_ bytes: UnsafeRawBufferPointer, on gpu: MTLDevice) -> BufferSlice {
        while pageIndex < pages.count && offset + bytes.count > pages[pageIndex].length {
            pageIndex += 1
            offset = 0
        }
        if pageIndex == pages.count {
            let size = max(256 * 1024, bytes.count)
            pages.append(gpu.makeBuffer(length: size, options: .storageModeShared)!)
        }
        let page = pages[pageIndex]
        let slice = BufferSlice(buffer: page, offset: offset)
        page.contents().advanced(by: offset).copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
        offset = (offset + bytes.count + 15) & ~15
        return slice
    }
}

private struct PipelineKey: Hashable {
    let vertex: String
    let fragment: String
    let blend: String
    let layout: Data
}

private final class AudioStem {
    let audio: AVAudioPlayer
    private let origin: Double
    private var scheduledTime = 0.0

    init(audio: AVAudioPlayer, origin: Double, speed: Double = 1, gain: Double = 1) {
        self.audio = audio
        self.origin = origin
        audio.enableRate = abs(speed - 1) > 0.0001
        audio.rate = Float(min(max(speed, 0.5), 2))
        audio.volume = Float(min(max(gain, 0), 1))
    }

    func seek(elapsed: Double) -> Bool {
        let position = max(0, elapsed - origin) * Double(audio.rate)
        guard position < audio.duration else { return false }
        audio.currentTime = position
        return audio.prepareToPlay()
    }

    func play(elapsed: Double, anchor: Double) -> Bool {
        scheduledTime = anchor + max(0, origin - elapsed)
        return audio.play(atTime: scheduledTime)
    }

    func clock() -> Double? {
        guard audio.isPlaying, audio.deviceCurrentTime >= scheduledTime else { return nil }
        return origin + audio.currentTime / Double(audio.rate)
    }

    static func makeWav(pcm: Data, sampleRate: UInt32) -> Data {
        let size = UInt32(pcm.count)
        var wav = Data(capacity: pcm.count + 44)
        func append<T: FixedWidthInteger>(_ number: T) {
            var value = number.littleEndian
            withUnsafeBytes(of: &value) { wav.append(contentsOf: $0) }
        }
        wav.append(contentsOf: "RIFF".utf8)
        append(36 + size)
        wav.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1)) // PCM
        append(UInt16(2)) // Stereo
        append(sampleRate)
        append(sampleRate * 4)
        append(UInt16(4))
        append(UInt16(16))
        wav.append(contentsOf: "data".utf8)
        append(size)
        wav.append(pcm)
        return wav
    }
}

private final class LevelSong: NSObject, SongTrack {
    private let song: AudioStem?
    private let hits: AudioStem?

    init(song: AudioStem?, hits: AudioStem?) {
        self.song = song
        self.hits = hits
    }

    func play(elapsed: Double) -> Double {
        halt()
        let stems = [song, hits].compactMap { $0 }.filter { $0.seek(elapsed: elapsed) }
        guard let first = stems.first else { return -1 }
        let lead = 0.08
        let anchor = first.audio.deviceCurrentTime + lead
        let hostStart = CACurrentMediaTime() + lead
        var started = false
        for stem in stems {
            if stem.play(elapsed: elapsed, anchor: anchor) { started = true }
        }
        return started ? hostStart : -1
    }

    func halt() {
        song?.audio.stop()
        hits?.audio.stop()
    }

    func clock() -> Double { hits?.clock() ?? song?.clock() ?? -1 }

    func setHitsEnabled(enabled: Bool) {
        let volume: Float = enabled ? 1 : 0
        if let audio = hits?.audio, audio.volume != volume { audio.volume = volume }
    }
}

private final class PickedFolder: NSObject, ChartFolder {
    private let root: URL
    private let directory: URL
    private let singleFile: Bool

    init(root: URL, directory: URL, singleFile: Bool) {
        self.singleFile = singleFile
        self.root = root
        self.directory = directory
    }

    // Some local Files URLs are already readable without opening an additional scope.
    // Only balance access that was actually acquired, and coordinate each provider read.
    private static func coordinated(_ url: URL, scopedAccess: Bool = true, read: (URL) throws -> Void) throws {
        let scoped = scopedAccess && url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var failure: Error?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { item in
            do { try read(item) } catch { failure = error }
        }
        if let error = coordinationError { throw error }
        if let error = failure { throw error }
    }

    func readSong(filename: String, title: String) -> Data? {
        guard !singleFile else { return nil }
        if !filename.isEmpty, let exact = readAsset(relativePath: filename) { return exact }
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        let files = (try? FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        let audio = files.filter { ["ogg", "mp3", "m4a", "wav", "aac", "flac", "caf"].contains($0.pathExtension.lowercased()) }
        let matches = audio.filter { $0.deletingPathExtension().lastPathComponent.caseInsensitiveCompare(title) == .orderedSame }
        let candidates = matches.count == 1 ? matches : audio
        guard candidates.count == 1 else { return nil }
        return readAsset(relativePath: candidates[0].lastPathComponent)
    }

    func readAsset(relativePath: String) -> Data? {
        let path = relativePath.replacingOccurrences(of: "\\", with: "/")
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"),
              !path.contains(":"), !path.split(separator: "/").contains("..") else { return nil }
        if singleFile && path != root.lastPathComponent { return nil }
        let file = singleFile ? root : directory.appendingPathComponent(path)
        let scoped = !singleFile && root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        let base = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        func contained(_ url: URL) -> Bool {
            let parts = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            return singleFile ? parts == base : parts.count > base.count && parts.starts(with: base)
        }
        guard contained(file) else { return nil }
        var result: Data?
        do {
            try Self.coordinated(file, scopedAccess: !singleFile) { url in
                guard contained(url) else { return }
                result = try Self.contents(url, limit: 128 << 20)
            }
        } catch { return nil }
        return result
    }

    private static func contents(_ url: URL, limit: Int) throws -> Data {
        let meta = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard meta.isRegularFile != false, meta.isSymbolicLink != true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        if let size = meta.fileSize, size > limit { throw CocoaError(.fileReadTooLarge) }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var data = Data()
        while let part = try input.read(upToCount: min(1 << 20, limit + 1 - data.count)), !part.isEmpty {
            guard data.count + part.count <= limit else { throw CocoaError(.fileReadTooLarge) }
            data.append(part)
        }
        guard !data.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    static func scan(_ root: URL, folderOnly: Bool, receiver: LevelReceiver) {
        let scoped = folderOnly && root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        var files = [URL]()
        var issue: String?
        if folderOnly {
            do {
                // Release directory coordination before reading individual documents or parsing levels.
                try coordinated(root, scopedAccess: false) { folder in
                    guard let items = FileManager.default.enumerator(at: folder,
                        includingPropertiesForKeys: [.isSymbolicLinkKey], options: [.skipsHiddenFiles],
                        errorHandler: { _, error in issue = error.localizedDescription; return true })
                    else { throw CocoaError(.fileReadNoPermission) }
                    for case let url as URL in items {
                        if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
                            items.skipDescendants()
                            continue
                        }
                        let ext = url.pathExtension.lowercased()
                        if ext == "adofai" || ext == "zip" { files.append(url) }
                    }
                }
            } catch {
                issue = error.localizedDescription
            }
        } else {
            files = [root]
        }

        for file in files {
            autoreleasepool {
                let parent = file.deletingLastPathComponent()
                let provider = PickedFolder(root: root, directory: parent, singleFile: !folderOnly)
                let title = folderOnly
                    ? file.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
                    : file.lastPathComponent
                do {
                    try coordinated(file, scopedAccess: folderOnly) { url in
                        switch file.pathExtension.lowercased() {
                        case "zip":
                            let data = try contents(url, limit: 128 << 20)
                            ChartZip.scan(data: data, file: file, title: title, provider: provider, receiver: receiver)
                        case "adofai":
                            let bytes = try contents(url, limit: 32 << 20)
                            guard let text = chartText(bytes) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
                            receiver.add(json: text, title: title, directory: parent.absoluteString,
                                         path: file.absoluteString, folder: provider)
                        default:
                            issue = ".adofai / .zip"
                        }
                    }
                } catch {
                    if issue == nil { issue = title + " · " + error.localizedDescription }
                }
            }
        }
        let found = !files.isEmpty || issue != nil
        let detail = issue ?? (files.count == 1 ? files.first?.lastPathComponent : nil)
        DispatchQueue.main.async { receiver.finish(found: found, issue: detail) }
    }
}

final class MetalRenderer: NSObject, IosHost, MTKViewDelegate, UIDocumentPickerDelegate {
    let view: MTKView
    private let gpu: MTLDevice
    private let queue: MTLCommandQueue
    private var command: MTLCommandBuffer?
    private var encoder: MTLRenderCommandEncoder?
    private var encoderTarget: MTLTexture?
    private var drawable: CAMetalDrawable?
    private var functions = [String: MTLFunction]()
    private var pipelines = [PipelineKey: MTLRenderPipelineState]()
    private var samplers = [Int: MTLSamplerState]()
    private var boundImages = [Int: ImageBinding]()
    private let freeFrames = DispatchSemaphore(value: 3)
    private let frameUploads = [FrameUploads(), FrameUploads(), FrameUploads()]
    private var frameIndex = 0
    private var uploads: FrameUploads?
    private lazy var white = texture(width: 1, height: 1, pixels: Data(repeating: 255, count: 4),
                                     format: "RGBA8", linear: true, clamp: true, mipmapped: false) as! ImageBinding
    private var loop: FrameLoop?

    private nonisolated func activatePlayback() throws {
        let session = AVAudioSession.sharedInstance()
        if session.category != .playback {
            try session.setCategory(.playback, mode: .default)
        }
        try session.setActive(true)
    }

    private var receiver: LevelReceiver?
    private var pickingFolder = false
    private var resourceReceiver: ResourceReceiver?
    weak var presenter: UIViewController?

    nonisolated func makeTrack(song: Data?, hits: Data?, hitRate: Int32, speed: Double, gain: Double,
                               musicDelay: Double, hitOrigin: Double) -> SongTrack? {
        guard song != nil || hits != nil else { return nil }
        do {
            try activatePlayback()
        } catch {
            NSLog("ADOKTL audio session: %@", error.localizedDescription)
            return nil
        }
        let music = song.flatMap { bytes -> AudioStem? in
            var data = bytes
            if bytes.starts(with: "OggS".utf8) {
                var length: Int32 = 0
                let pcm = bytes.withUnsafeBytes { buffer in
                    ADOKTLDecodeVorbis(buffer.bindMemory(to: UInt8.self).baseAddress, Int32(buffer.count), &length)
                }
                guard let pcm = pcm else {
                    NSLog("ADOKTL: invalid or unsupported Ogg Vorbis stream")
                    return nil
                }
                data = Data(bytesNoCopy: pcm, count: Int(length), deallocator: .free)
            }
            do {
                return AudioStem(audio: try AVAudioPlayer(data: data), origin: musicDelay, speed: speed, gain: gain)
            } catch {
                NSLog("ADOKTL music: %@", error.localizedDescription)
                return nil
            }
        }
        let hitTrack = hits.flatMap { pcm -> AudioStem? in
            let wav = AudioStem.makeWav(pcm: pcm, sampleRate: UInt32(hitRate))
            do {
                return AudioStem(audio: try AVAudioPlayer(data: wav), origin: hitOrigin)
            } catch {
                NSLog("ADOKTL hit track: %@", error.localizedDescription)
                return nil
            }
        }
        guard music != nil || hitTrack != nil else { return nil }
        return LevelSong(song: music, hits: hitTrack)
    }

    func suspendPlayback() {
        loop?.suspendPlayback()
    }

    func surface() -> UIView { view }

    func rasterizeDecoration(text: String) -> Data? {
        let plain = text.replacingOccurrences(of: "</?(?:color|size|b|i|material|quad)[^>]*>", with: "",
                                              options: [.regularExpression, .caseInsensitive])
        guard !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let lines = plain.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n").map { $0 as NSString }
        func style(size: CGFloat) -> [NSAttributedString.Key: Any] {
            [.font: UIFont.boldSystemFont(ofSize: size), .foregroundColor: UIColor.white]
        }
        let nominal = style(size: 100)
        let maxWidth = lines.map { $0.size(withAttributes: nominal).width }.max() ?? 0
        let maxHeight = UIFont.boldSystemFont(ofSize: 100).lineHeight * CGFloat(lines.count)
        let scale = min(1, 952 / max(1, maxWidth), 532 / max(1, maxHeight))
        let attributes = style(size: 100 * scale)
        let lineHeight = UIFont.boldSystemFont(ofSize: 100 * scale).lineHeight
        let widths = lines.map { $0.size(withAttributes: attributes).width }
        let size = CGSize(width: min(960, ceil(widths.max() ?? 0) + 8),
                          height: min(540, ceil(lineHeight * CGFloat(lines.count)) + 8))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).pngData { _ in
            for (index, line) in lines.enumerated() {
                line.draw(at: CGPoint(x: (size.width - widths[index]) * 0.5, y: 4 + CGFloat(index) * lineHeight),
                          withAttributes: attributes)
            }
        }
    }

    func animate(loop: FrameLoop?) {
        self.loop = loop
        redraw()
    }

    func redraw() {
        let continuous = loop?.playing == true
        view.enableSetNeedsDisplay = !continuous
        view.isPaused = !continuous
        if !continuous && loop != nil { view.setNeedsDisplay() }
    }

    @objc private func tapped() {
        loop?.tap()
    }

    func pickResource(receiver: ResourceReceiver) {
        guard let presenter = presenter, presenter.presentedViewController == nil else { return }
        resourceReceiver = receiver
        let type = UTType(filenameExtension: "xz") ?? .data
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [type], asCopy: true)
        picker.delegate = self
        presenter.present(picker, animated: true)
    }

    // The app's own Files directory does not need a system Open confirmation.
    func openLocalLevels(receiver: LevelReceiver) {
        guard let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            receiver.finish(found: true, issue: nil)
            return
        }
        receiver.scanning()
        DispatchQueue.global(qos: .userInitiated).async {
            PickedFolder.scan(folder, folderOnly: true, receiver: receiver)
        }
    }

    func pickLevel(receiver: LevelReceiver, folderOnly: Bool) {
        guard let presenter = presenter, presenter.presentedViewController == nil else {
            receiver.finish(found: true, issue: nil)
            return
        }
        self.receiver = receiver
        pickingFolder = folderOnly
        // Folder access is in place. Import a standalone chart or ZIP into the app's sandbox.
        let picker: UIDocumentPickerViewController
        if folderOnly {
            picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        } else {
            picker = UIDocumentPickerViewController(forOpeningContentTypes: [.zip, .data], asCopy: true)
        }
        picker.modalPresentationStyle = .fullScreen
        picker.shouldShowFileExtensions = true
        picker.allowsMultipleSelection = false
        picker.delegate = self
        presenter.present(picker, animated: true)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        receiver?.cancel()
        receiver = nil
        resourceReceiver = nil
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentAt url: URL) {
        documentPicker(controller, didPickDocumentsAt: [url])
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        if let resource = resourceReceiver {
            resourceReceiver = nil
            if let file = urls.first { resource.submit(path: file.path) }
            return
        }
        guard let selection = receiver else { return }
        receiver = nil
        guard let url = urls.first else {
            selection.finish(found: true, issue: nil)
            return
        }
        let folderOnly = pickingFolder
        let start = {
            selection.scanning()
            DispatchQueue.global(qos: .userInitiated).async {
                PickedFolder.scan(url, folderOnly: folderOnly, receiver: selection)
            }
        }
        // Dismiss the exact picker, not the Compose presenter. Keep the selection alive through the transition.
        if controller.isBeingDismissed, let transition = controller.transitionCoordinator {
            if transition.animate(alongsideTransition: nil, completion: { _ in start() }) { return }
        } else if let presenting = controller.presentingViewController {
            presenting.dismiss(animated: false, completion: start)
            return
        }
        start()
    }

    override init() {
        let device = MTLCreateSystemDefaultDevice()!
        gpu = device
        queue = device.makeCommandQueue()!
        view = MTKView(frame: .zero, device: device)
        super.init()
        view.framebufferOnly = false
        view.isOpaque = true
        view.colorPixelFormat = .bgra8Unorm
        view.delegate = self
        view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        view.isPaused = true
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        if view.isPaused && loop != nil { view.setNeedsDisplay() }
    }

    func draw(in view: MTKView) {
        guard let loop = loop else { return }
        loop.tick(timestamp: CACurrentMediaTime())
        guard freeFrames.wait(timeout: .now()) == .success else {
            if view.isPaused { view.setNeedsDisplay() }
            return
        }
        guard let frame = view.currentDrawable else {
            freeFrames.signal()
            return
        }
        let arena = frameUploads[frameIndex]
        arena.reset()
        uploads = arena
        drawable = frame
        loop.frame(width: Int32(frame.texture.width), height: Int32(frame.texture.height))
        drawable = nil
        uploads = nil
    }

    func upload(bytes: Data, dynamic: Bool) -> Any {
        bytes.withUnsafeBytes { raw in
            if dynamic, let uploads = uploads { return uploads.store(raw, on: gpu) }
            let buffer = gpu.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared)!
            return BufferSlice(buffer: buffer, offset: 0)
        }
    }

    func texture(width: Int32, height: Int32, pixels: Data?, format: String,
                 linear: Bool, clamp: Bool, mipmapped: Bool) -> Any {
        let pixelFormat: MTLPixelFormat
        switch format {
        case "target": pixelFormat = .bgra8Unorm
        case "RGBA8_SRGB": pixelFormat = mipmapped ? .rgba8Unorm : .rgba8Unorm_srgb
        case "R8": pixelFormat = .r8Unorm
        default: pixelFormat = .rgba8Unorm
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat,
            width: Int(width), height: Int(height), mipmapped: mipmapped)
        if pixels == nil { desc.storageMode = .private }
        desc.usage = pixels == nil ? [.shaderRead, .renderTarget] : .shaderRead
        let image = gpu.makeTexture(descriptor: desc)!
        if let pixels = pixels {
            let row = image.width * (format == "R8" ? 1 : 4)
            precondition(pixels.count >= row * image.height)
            pixels.withUnsafeBytes {
                image.replace(region: MTLRegionMake2D(0, 0, image.width, image.height),
                              mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: row)
            }
            if image.mipmapLevelCount > 1 {
                let command = queue.makeCommandBuffer()!
                let blit = command.makeBlitCommandEncoder()!
                blit.generateMipmaps(for: image)
                blit.endEncoding()
                command.commit()
            }
        }
        let key = (linear ? 1 : 0) + (clamp ? 2 : 0) + (mipmapped ? 4 : 0)
        if samplers[key] == nil {
            let sampler = MTLSamplerDescriptor()
            sampler.minFilter = linear ? .linear : .nearest
            sampler.magFilter = sampler.minFilter
            sampler.mipFilter = mipmapped ? (linear ? .linear : .nearest) : .notMipmapped
            sampler.sAddressMode = clamp ? .clampToEdge : .repeat
            sampler.tAddressMode = sampler.sAddressMode
            samplers[key] = gpu.makeSamplerState(descriptor: sampler)
        }
        return ImageBinding(texture: image, sampler: samplers[key]!)
    }

    private func shader(_ name: String) -> MTLFunction {
        if let cached = functions[name] { return cached }
        do {
            let url = Bundle.main.url(forResource: name, withExtension: "metal", subdirectory: "shaders")!
            let options = MTLCompileOptions()
            // Filter noise uses fract/hash operations that are sensitive to reassociation.
            options.fastMathEnabled = !name.hasPrefix("FILTER")
            let library = try gpu.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: options)
            let function = library.makeFunction(name: "main0")!
            functions[name] = function
            return function
        } catch {
            fatalError("Metal shader \(name): \(error)")
        }
    }

    func pipeline(vertex: String, fragment: String, blend: String, layout: Data) -> Any {
        let key = PipelineKey(vertex: vertex, fragment: fragment, blend: blend, layout: layout)
        if let cached = pipelines[key] { return cached }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = shader(vertex + ".vert")
        desc.fragmentFunction = shader(fragment + ".frag")
        let vertices = MTLVertexDescriptor()
        let formats: [MTLVertexFormat] = [.invalid, .float, .float2, .float3, .float4]
        layout.withUnsafeBytes { raw in
            let fields = raw.bindMemory(to: Int32.self).map(Int.init)
            for i in stride(from: 0, to: fields.count, by: 5) {
                let slot = fields[i]
                let stream = vertices.layouts[slot]!
                stream.stride = fields[i + 1]
                stream.stepFunction = slot == 1 ? .perVertex : .perInstance
                stream.stepRate = 1
                let attribute = vertices.attributes[fields[i + 2]]!
                attribute.format = formats[fields[i + 3]]
                attribute.offset = fields[i + 4]
                attribute.bufferIndex = slot
            }
        }
        desc.vertexDescriptor = vertices
        let color = desc.colorAttachments[0]!
        color.pixelFormat = view.colorPixelFormat
        color.isBlendingEnabled = blend != "OPAQUE"
        color.sourceRGBBlendFactor = .one
        color.destinationRGBBlendFactor = .oneMinusSourceAlpha
        color.sourceAlphaBlendFactor = .one
        color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        switch blend {
        case "ALPHA": color.sourceRGBBlendFactor = .sourceAlpha
        case "ADDITIVE":
            color.sourceRGBBlendFactor = .sourceAlpha
            color.destinationRGBBlendFactor = .one
            color.sourceAlphaBlendFactor = .sourceAlpha
            color.destinationAlphaBlendFactor = .one
        case "SCREEN":
            color.sourceRGBBlendFactor = .oneMinusDestinationColor
            color.destinationRGBBlendFactor = .one
            color.sourceAlphaBlendFactor = .oneMinusDestinationAlpha
            color.destinationAlphaBlendFactor = .one
        case "MULTIPLY":
            color.sourceRGBBlendFactor = .destinationColor
            color.destinationRGBBlendFactor = .zero
            color.sourceAlphaBlendFactor = .destinationAlpha
            color.destinationAlphaBlendFactor = .zero
        default: break
        }
        do {
            let state = try gpu.makeRenderPipelineState(descriptor: desc)
            pipelines[key] = state
            return state
        } catch {
            fatalError("Metal pipeline \(vertex)/\(fragment): \(error)")
        }
    }

    func begin() {
        command = queue.makeCommandBuffer()
    }

    private func image(_ target: Any?) -> MTLTexture {
        (target as? ImageBinding)?.texture ?? drawable!.texture
    }

    private func endPass() {
        encoder?.endEncoding()
        encoder = nil
        encoderTarget = nil
        boundImages.removeAll(keepingCapacity: true)
    }

    func pass(target: Any?, x: Int32, y: Int32, width: Int32, height: Int32,
              clear: Bool, red: Float, green: Float, blue: Float, alpha: Float) {
        let image = self.image(target)
        if clear || encoder == nil || encoderTarget !== image {
            endPass()
            let pass = MTLRenderPassDescriptor()
            let color = pass.colorAttachments[0]!
            color.texture = image
            color.loadAction = clear ? .clear : .load
            color.storeAction = .store
            color.clearColor = MTLClearColorMake(Double(red), Double(green), Double(blue), Double(alpha))
            encoder = command!.makeRenderCommandEncoder(descriptor: pass)!
            encoderTarget = image
        }
        encoder!.setViewport(MTLViewport(originX: Double(x), originY: Double(image.height - Int(y) - Int(height)),
                                         width: Double(width), height: Double(height), znear: 0, zfar: 1))
    }

    func blitImage(source: Any?, destination: Any?) {
        endPass()
        let src = image(source)
        let dst = image(destination)
        let blit = command!.makeBlitCommandEncoder()!
        blit.copy(from: src, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: min(src.width, dst.width), height: min(src.height, dst.height), depth: 1),
                  to: dst, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin())
        blit.endEncoding()
    }

    func bindTexture(image: Any, slot: Int32) {
        let binding = image as! ImageBinding
        let index = Int(slot)
        let previous = boundImages[index]
        if previous?.texture !== binding.texture { encoder!.setFragmentTexture(binding.texture, index: index) }
        if previous?.sampler !== binding.sampler { encoder!.setFragmentSamplerState(binding.sampler, index: index) }
        boundImages[index] = binding
    }

    func draw(state: Any, vertices: Any, indices: Any, instances: Any?, params: Data,
              count: Int32, copies: Int32, cull: String) {
        let pass = encoder!
        for unit in 1...10 where boundImages[unit] == nil { bindTexture(image: white, slot: Int32(unit)) }
        pass.setRenderPipelineState(state as! MTLRenderPipelineState)
        pass.setFrontFacing(.counterClockwise)
        pass.setCullMode(cull == "BACK" ? .back : cull == "FRONT" ? .front : .none)
        let vertices = vertices as! BufferSlice
        let indices = indices as! BufferSlice
        let instances = instances as? BufferSlice
        pass.setVertexBuffer(vertices.buffer, offset: vertices.offset, index: 1)
        pass.setVertexBuffer(instances?.buffer, offset: instances?.offset ?? 0, index: 2)
        params.withUnsafeBytes {
            pass.setVertexBytes($0.baseAddress!, length: $0.count, index: 0)
            pass.setFragmentBytes($0.baseAddress!, length: $0.count, index: 0)
        }
        pass.drawIndexedPrimitives(type: .triangle, indexCount: Int(count), indexType: .uint32,
                                   indexBuffer: indices.buffer, indexBufferOffset: indices.offset, instanceCount: Int(copies))
    }

    func finish() {
        endPass()
        let command = command!
        command.present(drawable!)
        // A single Metal command queue completes frames in submission order.
        command.addCompletedHandler { [freeFrames] _ in freeFrames.signal() }
        command.commit()
        frameIndex = (frameIndex + 1) % frameUploads.count
        self.command = nil
    }
}
