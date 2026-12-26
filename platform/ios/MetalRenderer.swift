import AVFoundation
import AdoktlKit
import MetalKit
import UIKit
import UniformTypeIdentifiers

private struct ImageBinding {
    let texture: MTLTexture
    let sampler: MTLSamplerState
}

private final class LevelSong: NSObject, SongTrack {
    private let audio: AVAudioPlayer
    private let delay: Double
    private var scheduledTime = 0.0

    init(data: Data, speed: Double, gain: Double, delay: Double) throws {
        audio = try AVAudioPlayer(data: data)
        self.delay = delay
        super.init()
        audio.enableRate = true
        audio.rate = Float(min(max(speed, 0.5), 2))
        audio.volume = Float(min(max(gain, 0), 1))
        audio.prepareToPlay()
    }

    func play(elapsed: Double, lead: Double) -> Double {
        audio.stop()
        let position = max(0, elapsed - delay) * Double(audio.rate)
        guard position < audio.duration else { return audio.deviceCurrentTime + lead }
        audio.currentTime = position
        audio.prepareToPlay()
        let anchor = audio.deviceCurrentTime + lead
        scheduledTime = anchor + max(0, delay - elapsed)
        audio.play(atTime: scheduledTime)
        return anchor
    }

    func halt() { audio.stop() }

    func clock() -> Double {
        guard audio.isPlaying, audio.deviceCurrentTime >= scheduledTime else { return -1 }
        return delay + audio.currentTime / Double(audio.rate)
    }
}

private final class HitVoice {
    let audio: AVAudioPlayer
    var busyUntil = 0.0

    init(_ audio: AVAudioPlayer) { self.audio = audio }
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
    private var drawable: CAMetalDrawable?
    private var functions = [String: MTLFunction]()
    private var samplers = [Int: MTLSamplerState]()
    private lazy var white = texture(width: 1, height: 1, pixels: Data(repeating: 255, count: 4),
                                     format: "RGBA8", linear: true, clamp: true) as! ImageBinding
    private var loop: FrameLoop?
    private var hits = [String: [HitVoice]]()
    private lazy var hitClock: AVAudioPlayer? = {
        // A short silent WAV keeps the shared device clock moving through countdowns and gaps.
        let sampleRate: UInt32 = 44_100
        let pcmSize = sampleRate / 10 * 2
        var data = Data()
        func append<T: FixedWidthInteger>(_ number: T) {
            var value = number.littleEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        append(36 + pcmSize)
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1)) // PCM
        append(UInt16(1)) // Mono
        append(sampleRate)
        append(sampleRate * 2)
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: "data".utf8)
        append(pcmSize)
        data.append(Data(repeating: 0, count: Int(pcmSize)))
        let player = try? AVAudioPlayer(data: data)
        player?.numberOfLoops = -1
        return player
    }()

    private nonisolated func activatePlayback() throws {
        let session = AVAudioSession.sharedInstance()
        if session.category != .playback {
            try session.setCategory(.playback, mode: .default)
        }
        try session.setActive(true)
    }

    func prepareHit(key: String, bytes: Data) {
        guard hits[key] == nil else { return }
        do {
            try activatePlayback()
            let sample = try AVAudioPlayer(data: bytes)
            sample.prepareToPlay()
            hits[key] = [HitVoice(sample)]
        } catch {
            NSLog("ADOKTL hit %@: %@", key, error.localizedDescription)
        }
    }

    func startHitClock() -> Double {
        guard !hits.isEmpty, let clock = hitClock, clock.play() else { return -1 }
        return clock.deviceCurrentTime
    }

    func hitDeviceTime() -> Double {
        guard !hits.isEmpty else { return -1 }
        return hitClock?.deviceCurrentTime ?? -1
    }

    func scheduleHit(key: String, gain: Double, deviceTime: Double) {
        guard let pool = hits[key], let first = pool.first else { return }
        let now = first.audio.deviceCurrentTime
        guard deviceTime >= now else { return }
        let voice: HitVoice
        // Scheduled players may not report isPlaying yet. Reuse only completed voices.
        if let idle = pool.first(where: { $0.busyUntil <= now }) {
            voice = idle
        } else if pool.count < 32, let data = first.audio.data, let extra = try? AVAudioPlayer(data: data) {
            voice = HitVoice(extra)
            hits[key, default: []].append(voice)
        } else {
            return
        }
        voice.audio.currentTime = 0
        voice.audio.volume = Float(min(1, max(0, gain)))
        voice.audio.prepareToPlay()
        if voice.audio.play(atTime: deviceTime) { voice.busyUntil = deviceTime + voice.audio.duration }
    }

    func stopHits() {
        for voices in hits.values {
            for voice in voices {
                voice.audio.stop()
                voice.busyUntil = 0
            }
        }
    }

    func stopHitClock() {
        if !hits.isEmpty { hitClock?.stop() }
    }

    func clearHits() {
        stopHits()
        stopHitClock()
        hits.removeAll()
    }
    private var receiver: LevelReceiver?
    private var pickingFolder = false
    private var resourceReceiver: ResourceReceiver?
    weak var presenter: UIViewController?

    nonisolated func makeTrack(bytes: Data, speed: Double, gain: Double, delay: Double) -> SongTrack? {
        do {
            try activatePlayback()
            let data: Data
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
            } else {
                data = bytes
            }
            return try LevelSong(data: data, speed: speed, gain: gain, delay: delay)
        } catch {
            NSLog("ADOKTL audio: %@", error.localizedDescription)
            return nil
        }
    }

    func suspendPlayback() {
        loop?.suspendPlayback()
    }

    func surface() -> UIView { view }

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
        guard let frame = view.currentDrawable else { return }
        drawable = frame
        loop.frame(width: Int32(frame.texture.width), height: Int32(frame.texture.height))
        drawable = nil
    }

    func upload(bytes: Data) -> Any {
        bytes.withUnsafeBytes { gpu.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)! }
    }

    func texture(width: Int32, height: Int32, pixels: Data?, format: String, linear: Bool, clamp: Bool) -> Any {
        let pixelFormat: MTLPixelFormat
        switch format {
        case "target": pixelFormat = .bgra8Unorm
        case "RGBA8_SRGB": pixelFormat = .rgba8Unorm_srgb
        case "R8": pixelFormat = .r8Unorm
        default: pixelFormat = .rgba8Unorm
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat,
            width: Int(width), height: Int(height), mipmapped: false)
        desc.usage = pixels == nil ? [.shaderRead, .renderTarget] : .shaderRead
        let image = gpu.makeTexture(descriptor: desc)!
        if let pixels = pixels {
            let row = image.width * (format == "R8" ? 1 : 4)
            precondition(pixels.count >= row * image.height)
            pixels.withUnsafeBytes {
                image.replace(region: MTLRegionMake2D(0, 0, image.width, image.height),
                              mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: row)
            }
        }
        let key = (linear ? 1 : 0) + (clamp ? 2 : 0)
        if samplers[key] == nil {
            let sampler = MTLSamplerDescriptor()
            sampler.minFilter = linear ? .linear : .nearest
            sampler.magFilter = sampler.minFilter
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
            let library = try gpu.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: nil)
            let function = library.makeFunction(name: "main0")!
            functions[name] = function
            return function
        } catch {
            fatalError("Metal shader \(name): \(error)")
        }
    }

    func pipeline(vertex: String, fragment: String, blend: String, layout: Data) -> Any {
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
        case "SCREEN":
            color.sourceRGBBlendFactor = .oneMinusDestinationColor
            color.destinationRGBBlendFactor = .one
        case "MULTIPLY":
            color.sourceRGBBlendFactor = .destinationColor
            color.destinationRGBBlendFactor = .zero
        default: break
        }
        do {
            return try gpu.makeRenderPipelineState(descriptor: desc)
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

    func pass(target: Any?, clear: Bool, red: Float, green: Float, blue: Float, alpha: Float) {
        encoder?.endEncoding()
        let pass = MTLRenderPassDescriptor()
        let color = pass.colorAttachments[0]!
        color.texture = image(target)
        color.loadAction = clear ? .clear : .load
        color.storeAction = .store
        color.clearColor = MTLClearColorMake(Double(red), Double(green), Double(blue), Double(alpha))
        encoder = command!.makeRenderCommandEncoder(descriptor: pass)!
        for unit in 1...10 { bindTexture(image: white, slot: Int32(unit)) }
    }

    func blitImage(source: Any?, destination: Any?) {
        encoder?.endEncoding()
        encoder = nil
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
        encoder!.setFragmentTexture(binding.texture, index: Int(slot))
        encoder!.setFragmentSamplerState(binding.sampler, index: Int(slot))
    }

    func draw(state: Any, vertices: Any, indices: Any, instances: Any?, params: Data, count: Int32, copies: Int32) {
        let pass = encoder!
        pass.setRenderPipelineState(state as! MTLRenderPipelineState)
        pass.setVertexBuffer(vertices as? MTLBuffer, offset: 0, index: 1)
        pass.setVertexBuffer(instances as? MTLBuffer, offset: 0, index: 2)
        params.withUnsafeBytes {
            pass.setVertexBytes($0.baseAddress!, length: $0.count, index: 0)
            pass.setFragmentBytes($0.baseAddress!, length: $0.count, index: 0)
        }
        pass.drawIndexedPrimitives(type: .triangle, indexCount: Int(count), indexType: .uint32,
                                   indexBuffer: indices as! MTLBuffer, indexBufferOffset: 0, instanceCount: Int(copies))
    }

    func finish() {
        encoder?.endEncoding()
        encoder = nil
        command!.present(drawable!)
        command!.commit()
        command = nil
    }
}
