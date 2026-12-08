import UIKit

final class PhotoPageViewController: UIViewController {
    let pageIndex: Int
    let entry: SMBEntry
    let server: SMBServer?
    private var deferFullLoad: Bool
    private var didStartFullLoad = false

    var onSingleTap: (() -> Void)?
    var onLoadedFileURL: ((URL) -> Void)?

    private(set) var loadedFileURL: URL?

    private let scrollView = UIScrollView()
    private let contentContainer = UIView()
    private let imageView = UIImageView()
    private let gifView = StreamingGIFView()
    private let progressBackground = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
    private let progressTrackLayer = CAShapeLayer()
    private let progressArcLayer = CAShapeLayer()
    private let progressLabel = UILabel()
    private let errorStack = UIStackView()
    private let errorLabel = UILabel()

    private var loadTask: Task<Void, Never>?
    private var mediaPixelSize: CGSize = .zero
    private var isShowingGIF = false

    var isZoomedIn: Bool {
        scrollView.zoomScale > scrollView.minimumZoomScale + 0.01
    }

    init(pageIndex: Int, entry: SMBEntry, server: SMBServer?, deferFullLoad: Bool = false) {
        self.pageIndex = pageIndex
        self.entry = entry
        self.server = server
        self.deferFullLoad = deferFullLoad
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        loadTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        setupViews()
        setupGestures()
        startLoadingMedia()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if !isZoomedIn {
            layoutMediaContainerForCurrentBounds()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if isShowingGIF {
            gifView.play()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        gifView.pause()
    }

    private func setupViews() {
        scrollView.frame = view.bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.delegate = self
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 5.0
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.bouncesZoom = true
        view.addSubview(scrollView)

        contentContainer.frame = view.bounds
        scrollView.addSubview(contentContainer)

        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        imageView.frame = contentContainer.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentContainer.addSubview(imageView)

        gifView.frame = contentContainer.bounds
        gifView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        gifView.isHidden = true
        contentContainer.addSubview(gifView)

        // Circular download progress pill
        progressBackground.layer.cornerRadius = 32
        progressBackground.clipsToBounds = true
        progressBackground.translatesAutoresizingMaskIntoConstraints = false
        progressBackground.isHidden = true
        view.addSubview(progressBackground)

        let ringPath = UIBezierPath(
            arcCenter: CGPoint(x: 32, y: 32),
            radius: 22,
            startAngle: -.pi / 2,
            endAngle: .pi * 1.5,
            clockwise: true
        )
        progressTrackLayer.path = ringPath.cgPath
        progressTrackLayer.strokeColor = UIColor.white.withAlphaComponent(0.22).cgColor
        progressTrackLayer.fillColor = UIColor.clear.cgColor
        progressTrackLayer.lineWidth = 3.2
        progressBackground.contentView.layer.addSublayer(progressTrackLayer)

        progressArcLayer.path = ringPath.cgPath
        progressArcLayer.strokeColor = UIColor.white.cgColor
        progressArcLayer.fillColor = UIColor.clear.cgColor
        progressArcLayer.lineWidth = 3.2
        progressArcLayer.lineCap = .round
        progressArcLayer.strokeEnd = 0.08
        progressBackground.contentView.layer.addSublayer(progressArcLayer)

        progressLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        progressLabel.textColor = .white
        progressLabel.textAlignment = .center
        progressLabel.translatesAutoresizingMaskIntoConstraints = false
        progressBackground.contentView.addSubview(progressLabel)

        // Error overlay
        errorStack.axis = .vertical
        errorStack.alignment = .center
        errorStack.spacing = 10
        errorStack.translatesAutoresizingMaskIntoConstraints = false
        errorStack.isHidden = true

        let icon = UIImageView(image: UIImage(systemName: "exclamationmark.triangle.fill"))
        icon.tintColor = .systemOrange
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 32)

        errorLabel.font = .systemFont(ofSize: 14)
        errorLabel.textColor = .white
        errorLabel.numberOfLines = 3
        errorLabel.textAlignment = .center

        let retryBtn = UIButton(type: .system)
        var config = UIButton.Configuration.filled()
        config.title = "重新加载"
        config.cornerStyle = .capsule
        retryBtn.configuration = config
        retryBtn.addTarget(self, action: #selector(handleRetry), for: .touchUpInside)

        errorStack.addArrangedSubview(icon)
        errorStack.addArrangedSubview(errorLabel)
        errorStack.addArrangedSubview(retryBtn)
        view.addSubview(errorStack)

        NSLayoutConstraint.activate([
            progressBackground.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            progressBackground.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            progressBackground.widthAnchor.constraint(equalToConstant: 64),
            progressBackground.heightAnchor.constraint(equalToConstant: 64),

            progressLabel.centerXAnchor.constraint(equalTo: progressBackground.contentView.centerXAnchor),
            progressLabel.centerYAnchor.constraint(equalTo: progressBackground.contentView.centerYAnchor),

            errorStack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            errorStack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            errorStack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 32),
            errorStack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -32)
        ])
    }

    private func setupGestures() {
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        singleTap.require(toFail: doubleTap)

        scrollView.addGestureRecognizer(singleTap)
        scrollView.addGestureRecognizer(doubleTap)
    }

    @objc private func handleSingleTap() {
        onSingleTap?()
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        if isZoomedIn {
            scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
        } else {
            let point = gesture.location(in: contentContainer)
            let targetScale: CGFloat = 2.6
            let width = scrollView.bounds.width / targetScale
            let height = scrollView.bounds.height / targetScale
            let rect = CGRect(
                x: point.x - width / 2,
                y: point.y - height / 2,
                width: width,
                height: height
            )
            scrollView.zoom(to: rect, animated: true)
        }
    }

    @objc private func handleRetry() {
        deferFullLoad = false
        didStartFullLoad = false
        startLoadingMedia()
    }

    /// Called when user finishes scrubbing the bottom thumbnail bar so this page upgrades from preview to full-res/GIF.
    func triggerFullLoadIfNeeded() {
        deferFullLoad = false
        guard loadedFileURL == nil, !didStartFullLoad else { return }
        startLoadingMedia()
    }

    private func startLoadingMedia() {
        loadTask?.cancel()
        errorStack.isHidden = true
        isShowingGIF = false
        gifView.stopAndClear()
        gifView.isHidden = true
        imageView.isHidden = false

        // Show cached thumbnail immediately as crisp placeholder
        if let thumb = MediaPipeline.shared.cachedMemoryThumbnail(for: entry) {
            imageView.image = thumb
            mediaPixelSize = thumb.size
            layoutMediaContainerForCurrentBounds()
        }

        let shouldFetchRemoteFull = !deferFullLoad
        if shouldFetchRemoteFull {
            didStartFullLoad = true
        }

        loadTask = Task { [weak self] in
            guard let self else { return }

            // If not in L1, grab L2 disk thumbnail fast (instant local read even during fast scrub)
            if self.imageView.image == nil,
               let diskThumb = try? await MediaPipeline.shared.thumbnail(for: self.entry, server: nil, priority: .high) {
                guard !Task.isCancelled else { return }
                self.imageView.image = diskThumb
                self.mediaPixelSize = diskThumb.size
                self.layoutMediaContainerForCurrentBounds()
            }

            // Check cached full image first (instant, no spinner — also works during scrubbing!)
            if let cachedURL = await MediaPipeline.shared.cachedFullImageURL(for: self.entry) {
                guard !Task.isCancelled else { return }
                await self.displayLoadedFile(at: cachedURL)
                return
            }

            // While user is rapidly scrubbing across thumbnails, stop here until scrubbing settles
            guard shouldFetchRemoteFull else {
                // If no local thumb yet, fetch a tiny thumbnail preview from SMB if needed
                if self.imageView.image == nil, let server = self.server,
                   let remoteThumb = try? await MediaPipeline.shared.thumbnail(for: self.entry, server: server, priority: .normal) {
                    guard !Task.isCancelled else { return }
                    self.imageView.image = remoteThumb
                    self.mediaPixelSize = remoteThumb.size
                    self.layoutMediaContainerForCurrentBounds()
                }
                return
            }

            guard let server = self.server else {
                self.showError("原图未缓存且服务器配置已移除")
                return
            }

            self.setProgressVisible(true, fraction: 0.05)

            do {
                let fileURL = try await MediaPipeline.shared.fullImageFileURL(
                    for: self.entry,
                    server: server,
                    priority: .high,
                    onProgress: { [weak self] fraction in
                        DispatchQueue.main.async {
                            self?.setProgressVisible(true, fraction: fraction)
                        }
                    }
                )
                guard !Task.isCancelled else { return }
                await self.displayLoadedFile(at: fileURL)
            } catch is CancellationError {
                return
            } catch {
                self.setProgressVisible(false, fraction: 0)
                self.showError(error.localizedDescription)
            }
        }
    }

    private func displayLoadedFile(at fileURL: URL) async {
        loadedFileURL = fileURL
        onLoadedFileURL?(fileURL)

        if entry.isGIF {
            setProgressVisible(false, fraction: 1.0)
            isShowingGIF = true
            gifView.isHidden = false
            gifView.loadGIF(at: fileURL, autoPlay: true) { [weak self] size in
                guard let self else { return }
                self.imageView.isHidden = true
                if size.width > 0 && size.height > 0 {
                    self.mediaPixelSize = size
                    self.layoutMediaContainerForCurrentBounds()
                }
            }
        } else {
            let decoded: UIImage? = await Task.detached(priority: .userInitiated) {
                ImageDecoder.loadDisplayImage(fileURL: fileURL, maxPixelDimension: 4096)
            }.value
            guard !Task.isCancelled else { return }
            setProgressVisible(false, fraction: 1.0)
            if let decoded {
                imageView.image = decoded
                mediaPixelSize = decoded.size
                layoutMediaContainerForCurrentBounds()
            } else {
                showError("无法解码该图片格式")
            }
        }
    }

    private func setProgressVisible(_ visible: Bool, fraction: Double) {
        progressBackground.isHidden = !visible
        guard visible else { return }
        let clamped = min(max(fraction, 0.04), 1.0)
        progressArcLayer.strokeEnd = CGFloat(clamped)
        progressLabel.text = "\(Int(clamped * 100))%"
    }

    private func showError(_ message: String) {
        errorLabel.text = message
        errorStack.isHidden = false
    }

    private func layoutMediaContainerForCurrentBounds() {
        let boundsSize = scrollView.bounds.size
        guard boundsSize.width > 0, boundsSize.height > 0 else { return }

        let targetFrame: CGRect
        if mediaPixelSize.width > 0 && mediaPixelSize.height > 0 {
            let imageAspect = mediaPixelSize.width / mediaPixelSize.height
            let viewAspect = boundsSize.width / boundsSize.height
            let fitWidth: CGFloat
            let fitHeight: CGFloat
            if imageAspect > viewAspect {
                fitWidth = boundsSize.width
                fitHeight = boundsSize.width / imageAspect
            } else {
                fitHeight = boundsSize.height
                fitWidth = boundsSize.height * imageAspect
            }
            targetFrame = CGRect(
                x: (boundsSize.width - fitWidth) / 2,
                y: (boundsSize.height - fitHeight) / 2,
                width: fitWidth,
                height: fitHeight
            )
        } else {
            targetFrame = CGRect(origin: .zero, size: boundsSize)
        }

        scrollView.zoomScale = 1.0
        contentContainer.frame = targetFrame
        scrollView.contentSize = targetFrame.size
        centerContentInScrollView()
    }

    private func centerContentInScrollView() {
        let boundsSize = scrollView.bounds.size
        var frameToCenter = contentContainer.frame

        if frameToCenter.size.width < boundsSize.width {
            frameToCenter.origin.x = (boundsSize.width - frameToCenter.size.width) / 2
        } else {
            frameToCenter.origin.x = 0
        }

        if frameToCenter.size.height < boundsSize.height {
            frameToCenter.origin.y = (boundsSize.height - frameToCenter.size.height) / 2
        } else {
            frameToCenter.origin.y = 0
        }

        contentContainer.frame = frameToCenter
    }
}

extension PhotoPageViewController: UIScrollViewDelegate {
    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        contentContainer
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerContentInScrollView()
    }
}
