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

    func play(elapsed: Double) {
        audio.stop()
        let position = max(0, elapsed - delay) * Double(audio.rate)
        guard position < audio.duration else { return }
        audio.currentTime = position
        scheduledTime = audio.deviceCurrentTime + max(0, delay - elapsed)
        audio.play(atTime: scheduledTime)
    }

    func halt() { audio.stop() }

    func clock() -> Double {
        guard audio.isPlaying, audio.deviceCurrentTime >= scheduledTime else { return -1 }
        return delay + audio.currentTime / Double(audio.rate)
    }
}

private final class PickedFolder: NSObject, ChartFolder {
    private let root: URL
    private let directory: URL

    init(root: URL, directory: URL) {
        self.root = root
        self.directory = directory
    }

    // Keep the original provider URL, and acquire access only for the current read.
    func readAsset(relativePath: String) -> Data? {
        guard root.startAccessingSecurityScopedResource() else { return nil }
        defer { root.stopAccessingSecurityScopedResource() }
        let path = relativePath.replacingOccurrences(of: "\\", with: "/")
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"),
              !path.contains(":"), !path.split(separator: "/").contains("..") else { return nil }
        let file = directory.appendingPathComponent(path)
        let base = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        func contained(_ url: URL) -> Bool {
            let parts = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            return parts.count > base.count && parts.starts(with: base)
        }
        guard contained(file) else { return nil }
        var data: Data?
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: file, options: .withoutChanges, error: &error) { url in
            guard contained(url),
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, let size = values.fileSize, size > 0, size <= 128 * 1024 * 1024
            else { return }
            data = try? Data(contentsOf: url, options: .mappedIfSafe)
        }
        return error == nil ? data : nil
    }

    static func scan(_ root: URL, receiver: LevelReceiver) {
        guard root.startAccessingSecurityScopedResource() else {
            DispatchQueue.main.async { receiver.finish(found: true) }
            return
        }
        defer { root.stopAccessingSecurityScopedResource() }
        var error: NSError?
        var found = false
        NSFileCoordinator().coordinate(readingItemAt: root, options: .withoutChanges, error: &error) { folder in
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
            guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles, .skipsPackageDescendants],
                errorHandler: { _, _ in found = true; return true }) else {
                found = true
                return
            }
            for case let file as URL in files {
                let ext = file.pathExtension.lowercased()
                guard ext == "adofai" || ext == "zip" else { continue }
                found = true
                autoreleasepool {
                    guard let meta = try? file.resourceValues(forKeys: keys),
                          meta.isRegularFile == true, meta.isSymbolicLink != true,
                          let size = meta.fileSize, size > 0, size <= 128 * 1024 * 1024 else { return }
                    let parent = file.deletingLastPathComponent()
                    let provider = PickedFolder(root: root, directory: parent)
                    let title = file.pathComponents.dropFirst(folder.pathComponents.count).joined(separator: "/")
                    if ext == "zip" {
                        ChartZip.scan(file: file, title: title, provider: provider, receiver: receiver)
                        return
                    }
                    guard size <= 32 * 1024 * 1024,
                          let text = try? String(contentsOf: file, encoding: .utf8) else { return }
                    receiver.add(json: text, title: title, directory: parent.absoluteString,
                                 path: file.absoluteString, folder: provider)
                }
            }
        }
        let hasCandidates = found || error != nil
        DispatchQueue.main.async { receiver.finish(found: hasCandidates) }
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
    private var receiver: LevelReceiver?
    private var resourceReceiver: ResourceReceiver?
    weak var presenter: UIViewController?

    func makeTrack(bytes: Data, speed: Double, gain: Double, delay: Double) -> SongTrack? {
        do {
            return try LevelSong(data: bytes, speed: speed, gain: gain, delay: delay)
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
        view.isPaused = loop == nil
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

    func pickLevel(receiver: LevelReceiver) {
        guard let presenter = presenter, presenter.presentedViewController == nil else { return }
        self.receiver = receiver
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.delegate = self
        presenter.present(picker, animated: true)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        receiver = nil
        resourceReceiver = nil
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        if let resource = resourceReceiver {
            resourceReceiver = nil
            if let file = urls.first { resource.submit(path: file.path) }
            return
        }
        guard let selection = receiver else { return }
        receiver = nil
        guard let folder = urls.first else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            PickedFolder.scan(folder, receiver: selection)
        }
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

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let loop = loop, let frame = view.currentDrawable else { return }
        drawable = frame
        loop.frame(width: Int32(frame.texture.width), height: Int32(frame.texture.height),
                   timestamp: CACurrentMediaTime())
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
