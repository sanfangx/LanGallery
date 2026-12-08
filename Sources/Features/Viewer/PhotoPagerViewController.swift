import SwiftUI
import UIKit

/// Lightweight imperative bridge allowing the bottom thumbnail scrubber to drive the UIPageViewController smoothly.
@MainActor
final class PhotoPagerControllerBridge: ObservableObject {
    weak var controller: PhotoPagerContainerController?

    func jumpTo(index: Int, deferFullLoad: Bool) {
        controller?.jumpToPage(at: index, deferFullLoad: deferFullLoad)
    }

    func commitActivePageFullLoad() {
        controller?.commitActivePageFullLoad()
    }
}

struct PhotoPagerRepresentable: UIViewControllerRepresentable {
    let items: [SMBEntry]
    let initialIndex: Int
    let serverResolver: (UUID) -> SMBServer?
    let preloadCount: Int
    let bridge: PhotoPagerControllerBridge

    let onPageChanged: (Int) -> Void
    let onToggleChrome: () -> Void
    let onDismiss: () -> Void
    let onActiveFileReady: (Int, URL) -> Void

    func makeUIViewController(context: Context) -> PhotoPagerContainerController {
        let vc = PhotoPagerContainerController(
            items: items,
            initialIndex: initialIndex,
            serverResolver: serverResolver,
            preloadCount: preloadCount
        )
        vc.onPageChanged = onPageChanged
        vc.onToggleChrome = onToggleChrome
        vc.onDismiss = onDismiss
        vc.onActiveFileReady = onActiveFileReady
        bridge.controller = vc
        return vc
    }

    func updateUIViewController(_ uiViewController: PhotoPagerContainerController, context: Context) {
        bridge.controller = uiViewController
        uiViewController.onPageChanged = onPageChanged
        uiViewController.onToggleChrome = onToggleChrome
        uiViewController.onDismiss = onDismiss
        uiViewController.onActiveFileReady = onActiveFileReady
    }
}

final class PhotoPagerContainerController: UIViewController {
    private let items: [SMBEntry]
    private var currentIndex: Int
    private let serverResolver: (UUID) -> SMBServer?
    private let preloadCount: Int

    var onPageChanged: ((Int) -> Void)?
    var onToggleChrome: (() -> Void)?
    var onDismiss: (() -> Void)?
    var onActiveFileReady: ((Int, URL) -> Void)?

    private let backdropView = UIView()
    private let pageVC: UIPageViewController
    private var dismissPanGesture: UIPanGestureRecognizer!

    init(
        items: [SMBEntry],
        initialIndex: Int,
        serverResolver: @escaping (UUID) -> SMBServer?,
        preloadCount: Int
    ) {
        self.items = items
        self.currentIndex = min(max(initialIndex, 0), max(items.count - 1, 0))
        self.serverResolver = serverResolver
        self.preloadCount = preloadCount
        self.pageVC = UIPageViewController(
            transitionStyle: .scroll,
            navigationOrientation: .horizontal,
            options: [.interPageSpacing: 20]
        )
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        MediaPipeline.shared.cancelAllPreloads()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        backdropView.backgroundColor = .black
        backdropView.frame = view.bounds
        backdropView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(backdropView)

        pageVC.dataSource = self
        pageVC.delegate = self

        addChild(pageVC)
        pageVC.view.frame = view.bounds
        pageVC.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        pageVC.view.backgroundColor = .clear
        view.addSubview(pageVC.view)
        pageVC.didMove(toParent: self)

        if let initialPage = makePage(at: currentIndex) {
            pageVC.setViewControllers([initialPage], direction: .forward, animated: false)
            scheduleAdjacentPreloads(around: currentIndex)
        }

        dismissPanGesture = UIPanGestureRecognizer(target: self, action: #selector(handleDismissPan(_:)))
        dismissPanGesture.delegate = self
        pageVC.view.addGestureRecognizer(dismissPanGesture)
    }

    func jumpToPage(at index: Int, deferFullLoad: Bool) {
        guard items.indices.contains(index) else { return }
        if index == currentIndex {
            if !deferFullLoad {
                commitActivePageFullLoad()
            }
            return
        }
        currentIndex = index
        if deferFullLoad {
            MediaPipeline.shared.cancelAllPreloads()
        }
        if let targetPage = makePage(at: index, deferFullLoad: deferFullLoad) {
            pageVC.setViewControllers([targetPage], direction: .forward, animated: false)
            if !deferFullLoad {
                scheduleAdjacentPreloads(around: index)
            }
        }
    }

    func commitActivePageFullLoad() {
        if let active = pageVC.viewControllers?.first as? PhotoPageViewController {
            active.triggerFullLoadIfNeeded()
            if let url = active.loadedFileURL {
                onActiveFileReady?(active.pageIndex, url)
            }
        }
        scheduleAdjacentPreloads(around: currentIndex)
    }

    private func makePage(at index: Int, deferFullLoad: Bool = false) -> PhotoPageViewController? {
        guard items.indices.contains(index) else { return nil }
        let entry = items[index]
        let server = serverResolver(entry.serverID)
        let page = PhotoPageViewController(
            pageIndex: index,
            entry: entry,
            server: server,
            deferFullLoad: deferFullLoad
        )
        page.onSingleTap = { [weak self] in
            self?.onToggleChrome?()
        }
        page.onLoadedFileURL = { [weak self] url in
            self?.onActiveFileReady?(index, url)
        }
        return page
    }

    private func scheduleAdjacentPreloads(around index: Int) {
        guard preloadCount > 0, items.indices.contains(index) else { return }
        let currentEntry = items[index]
        guard let server = serverResolver(currentEntry.serverID) else { return }

        var toPreload: [SMBEntry] = []
        // Prioritize next images slightly ahead of previous images
        for offset in 1...preloadCount {
            if items.indices.contains(index + offset), items[index + offset].serverID == server.id {
                toPreload.append(items[index + offset])
            }
            if items.indices.contains(index - offset), items[index - offset].serverID == server.id {
                toPreload.append(items[index - offset])
            }
        }
        MediaPipeline.shared.updatePreloads(entries: toPreload, server: server)
    }

    @objc private func handleDismissPan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: view)
        let velocity = gesture.velocity(in: view)

        switch gesture.state {
        case .changed:
            let vertical = max(0, translation.y)
            let progress = min(vertical / 280.0, 1.0)
            let scale = max(0.75, 1.0 - progress * 0.22)
            pageVC.view.transform = CGAffineTransform(translationX: translation.x * 0.45, y: vertical)
                .scaledBy(x: scale, y: scale)
            backdropView.alpha = max(0.15, 1.0 - progress * 0.85)

        case .ended, .cancelled:
            if translation.y > 115 || velocity.y > 750 {
                UIView.animate(withDuration: 0.2, animations: {
                    self.pageVC.view.transform = CGAffineTransform(translationX: 0, y: self.view.bounds.height * 0.5)
                        .scaledBy(x: 0.72, y: 0.72)
                    self.pageVC.view.alpha = 0
                    self.backdropView.alpha = 0
                }) { _ in
                    self.onDismiss?()
                }
            } else {
                UIView.animate(
                    withDuration: 0.28,
                    delay: 0,
                    usingSpringWithDamping: 0.85,
                    initialSpringVelocity: 0.4
                ) {
                    self.pageVC.view.transform = .identity
                    self.backdropView.alpha = 1.0
                }
            }
        default:
            break
        }
    }
}

extension PhotoPagerContainerController: UIGestureRecognizerDelegate {
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === dismissPanGesture,
              let currentPage = pageVC.viewControllers?.first as? PhotoPageViewController,
              !currentPage.isZoomedIn else {
            return false
        }
        let velocity = dismissPanGesture.velocity(in: view)
        // Trigger pull-to-dismiss only on predominantly downward vertical swipes
        return velocity.y > 0 && abs(velocity.y) > abs(velocity.x) * 1.35
    }
}

extension PhotoPagerContainerController: UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    func pageViewController(
        _ pageViewController: UIPageViewController,
        viewControllerBefore viewController: UIViewController
    ) -> UIViewController? {
        guard let page = viewController as? PhotoPageViewController else { return nil }
        return makePage(at: page.pageIndex - 1)
    }

    func pageViewController(
        _ pageViewController: UIPageViewController,
        viewControllerAfter viewController: UIViewController
    ) -> UIViewController? {
        guard let page = viewController as? PhotoPageViewController else { return nil }
        return makePage(at: page.pageIndex + 1)
    }

    func pageViewController(
        _ pageViewController: UIPageViewController,
        didFinishAnimating finished: Bool,
        previousViewControllers: [UIViewController],
        transitionCompleted completed: Bool
    ) {
        guard completed,
              let active = pageViewController.viewControllers?.first as? PhotoPageViewController else {
            return
        }
        currentIndex = active.pageIndex
        onPageChanged?(currentIndex)
        if let url = active.loadedFileURL {
            onActiveFileReady?(currentIndex, url)
        }
        scheduleAdjacentPreloads(around: currentIndex)
    }
}
