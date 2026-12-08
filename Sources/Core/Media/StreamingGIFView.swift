import ImageIO
import UIKit

private final class WeakDisplayLinkProxy: NSObject {
    weak var target: StreamingGIFView?
    init(target: StreamingGIFView) {
        self.target = target
    }
    @objc func tick(_ link: CADisplayLink) {
        if let target {
            target.handleDisplayLink(link)
        } else {
            link.invalidate()
        }
    }
}

/// Low-memory, CADisplayLink-driven streaming GIF player backed by on-disk CGImageSource.
/// Never decodes all frames into RAM; decodes only the next frame ahead on a background queue.
final class StreamingGIFView: UIView {
    private let decodeQueue = DispatchQueue(label: "com.langallery.gif.decode", qos: .userInteractive)

    private var imageSource: CGImageSource?
    private var frameCount: Int = 0
    private var frameDelays: [TimeInterval] = []
    private var currentFrameIndex: Int = 0
    private var accumulatedTime: TimeInterval = 0
    private var lastTimestamp: CFTimeInterval = 0

    private var nextDecodedIndex: Int?
    private var nextDecodedImage: CGImage?
    private var isDecodingNext = false
    private var loadGeneration: UInt64 = 0

    private var displayLink: CADisplayLink?
    private var isPlaying = false

    private(set) var naturalPixelSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.contentsGravity = .resizeAspect
        layer.masksToBounds = true
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        displayLink?.invalidate()
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            pause()
        }
    }

    func loadGIF(at fileURL: URL, autoPlay: Bool = true, onReady: ((CGSize) -> Void)? = nil) {
        stopAndClear()
        loadGeneration &+= 1
        let gen = loadGeneration

        decodeQueue.async { [weak self] in
            guard let self else { return }
            let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, options as CFDictionary) else {
                return
            }
            let count = CGImageSourceGetCount(source)
            guard count > 0 else { return }

            var delays: [TimeInterval] = []
            delays.reserveCapacity(count)
            for idx in 0..<count {
                delays.append(ImageDecoder.gifFrameDelay(source: source, index: idx))
            }

            let firstFrame = Self.decodeFrame(from: source, index: 0)
            let size: CGSize
            if let firstFrame {
                size = CGSize(width: firstFrame.width, height: firstFrame.height)
            } else {
                size = .zero
            }

            DispatchQueue.main.async { [weak self] in
                guard let self, self.loadGeneration == gen else { return }
                self.imageSource = source
                self.frameCount = count
                self.frameDelays = delays
                self.currentFrameIndex = 0
                self.naturalPixelSize = size
                if let firstFrame {
                    self.layer.contents = firstFrame
                }
                onReady?(size)

                if count > 1 && autoPlay {
                    self.play()
                }
            }
        }
    }

    func play() {
        guard frameCount > 1, !isPlaying else { return }
        isPlaying = true
        accumulatedTime = 0
        lastTimestamp = 0
        prefetchFrame(index: (currentFrameIndex + 1) % frameCount)

        let proxy = WeakDisplayLinkProxy(target: self)
        let link = CADisplayLink(target: proxy, selector: #selector(WeakDisplayLinkProxy.tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    func pause() {
        isPlaying = false
        displayLink?.invalidate()
        displayLink = nil
        lastTimestamp = 0
    }

    func stopAndClear() {
        pause()
        loadGeneration &+= 1
        imageSource = nil
        frameCount = 0
        frameDelays.removeAll()
        currentFrameIndex = 0
        nextDecodedIndex = nil
        nextDecodedImage = nil
        isDecodingNext = false
        naturalPixelSize = .zero
        layer.contents = nil
    }

    fileprivate func handleDisplayLink(_ link: CADisplayLink) {
        guard isPlaying, frameCount > 1, !frameDelays.isEmpty else { return }

        if lastTimestamp == 0 {
            lastTimestamp = link.timestamp
            return
        }
        let dt = min(link.timestamp - lastTimestamp, 0.25)
        lastTimestamp = link.timestamp
        accumulatedTime += dt

        let targetDelay = frameDelays[currentFrameIndex]
        guard accumulatedTime >= targetDelay else { return }

        let nextIdx = (currentFrameIndex + 1) % frameCount
        if nextDecodedIndex == nextIdx, let readyCG = nextDecodedImage {
            accumulatedTime = max(0, accumulatedTime - targetDelay)
            if accumulatedTime > targetDelay {
                accumulatedTime = 0
            }
            layer.contents = readyCG
            currentFrameIndex = nextIdx
            nextDecodedIndex = nil
            nextDecodedImage = nil
            prefetchFrame(index: (nextIdx + 1) % frameCount)
        } else if !isDecodingNext {
            prefetchFrame(index: nextIdx)
        }
    }

    private func prefetchFrame(index: Int) {
        guard let source = imageSource, !isDecodingNext else { return }
        isDecodingNext = true
        let gen = loadGeneration

        decodeQueue.async { [weak self] in
            let cg = Self.decodeFrame(from: source, index: index)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.loadGeneration == gen else { return }
                self.isDecodingNext = false
                if let cg {
                    self.nextDecodedIndex = index
                    self.nextDecodedImage = cg
                }
            }
        }
    }

    private static func decodeFrame(from source: CGImageSource, index: Int) -> CGImage? {
        let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let w = props?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let h = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
        let maxSide = max(w, h)
        if maxSide > 2048 {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, index, opts as CFDictionary)
        }
        let opts: [CFString: Any] = [
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldCache: false
        ]
        return CGImageSourceCreateImageAtIndex(source, index, opts as CFDictionary)
    }
}
