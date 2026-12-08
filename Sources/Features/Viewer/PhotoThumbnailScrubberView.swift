import SwiftUI
import UIKit

// MARK: - SwiftUI Bridge for Apple Photos-Style Bottom Thumbnail Scrubber

struct PhotoThumbnailScrubberView: UIViewRepresentable {
    let items: [SMBEntry]
    let currentIndex: Int
    let serverResolver: (UUID) -> SMBServer?
    let onScrubIndex: (Int) -> Void
    let onScrubSettled: (Int) -> Void
    let onTapIndex: (Int) -> Void

    func makeUIView(context: Context) -> ThumbnailScrubberStrip {
        let view = ThumbnailScrubberStrip(items: items, initialIndex: currentIndex)
        view.serverResolver = serverResolver
        view.onScrubIndex = onScrubIndex
        view.onScrubSettled = onScrubSettled
        view.onTapIndex = onTapIndex
        return view
    }

    func updateUIView(_ uiView: ThumbnailScrubberStrip, context: Context) {
        uiView.serverResolver = serverResolver
        uiView.onScrubIndex = onScrubIndex
        uiView.onScrubSettled = onScrubSettled
        uiView.onTapIndex = onTapIndex
        uiView.syncExternalIndex(currentIndex, animated: true)
    }
}

// MARK: - O(1) Apple Photos-Style Custom Layout (Handles 10,000+ Photos at 120Hz)

/// Computes exact frames in O(1) without caching an O(N) array:
/// - Inactive thumbnail: 22pt × 36pt (stride 24pt, 2pt gap)
/// - Active centered thumbnail: 40pt × 42pt with symmetric 8pt margins on both sides
/// - Active item `k` ALWAYS has centerX = `k * 24 + 26` and total content width is invariant: `24 * (N - 1) + 52`.
private final class ThumbnailScrubberLayout: UICollectionViewLayout {
    static let inactiveWidth: CGFloat = 22
    static let inactiveHeight: CGFloat = 36
    static let inactiveStride: CGFloat = 24 // 22 width + 2 gap
    static let activeWidth: CGFloat = 40
    static let activeHeight: CGFloat = 42
    static let activeLeadingPad: CGFloat = 6 // yields exact 8pt visual gap after inactive item (24-22=2, 2+6=8)
    static let trailingShift: CGFloat = 30   // activeWidth(40) + activeLeadingPad(6) + rightGap(8) - stride(24) = 30
    static let activeCenterOffset: CGFloat = activeLeadingPad + activeWidth / 2.0 // 26.0
    static let stripHeight: CGFloat = 50

    var activeIndex: Int = 0

    private var itemCount: Int {
        collectionView?.numberOfItems(inSection: 0) ?? 0
    }

    override var collectionViewContentSize: CGSize {
        let count = itemCount
        guard count > 0 else { return CGSize(width: 0, height: Self.stripHeight) }
        let width = CGFloat(count - 1) * Self.inactiveStride + Self.activeLeadingPad * 2 + Self.activeWidth
        return CGSize(width: width, height: collectionView?.bounds.height ?? Self.stripHeight)
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        guard let cv = collectionView else { return false }
        return cv.bounds.size != newBounds.size
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        let idx = indexPath.item
        guard idx >= 0 && idx < itemCount else { return nil }
        let attrs = UICollectionViewLayoutAttributes(forCellWith: indexPath)
        let totalH = collectionView?.bounds.height ?? Self.stripHeight

        if idx < activeIndex {
            let x = CGFloat(idx) * Self.inactiveStride
            let y = (totalH - Self.inactiveHeight) / 2.0
            attrs.frame = CGRect(x: x, y: y, width: Self.inactiveWidth, height: Self.inactiveHeight)
            attrs.zIndex = 0
        } else if idx == activeIndex {
            let x = CGFloat(idx) * Self.inactiveStride + Self.activeLeadingPad
            let y = (totalH - Self.activeHeight) / 2.0
            attrs.frame = CGRect(x: x, y: y, width: Self.activeWidth, height: Self.activeHeight)
            attrs.zIndex = 10
        } else {
            let x = CGFloat(idx) * Self.inactiveStride + Self.trailingShift
            let y = (totalH - Self.inactiveHeight) / 2.0
            attrs.frame = CGRect(x: x, y: y, width: Self.inactiveWidth, height: Self.inactiveHeight)
            attrs.zIndex = 0
        }
        return attrs
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        let count = itemCount
        guard count > 0 else { return [] }

        let minIdx = max(0, Int(floor((rect.minX - Self.trailingShift - 48) / Self.inactiveStride)))
        let maxIdx = min(count - 1, Int(ceil((rect.maxX + 48) / Self.inactiveStride)))
        guard minIdx <= maxIdx else { return [] }

        var result: [UICollectionViewLayoutAttributes] = []
        result.reserveCapacity(maxIdx - minIdx + 1)
        for idx in minIdx...maxIdx {
            if let attrs = layoutAttributesForItem(at: IndexPath(item: idx, section: 0)),
               attrs.frame.intersects(rect) {
                result.append(attrs)
            }
        }
        return result
    }
}

// MARK: - Scrubber UIKit View

final class ThumbnailScrubberStrip: UIView {
    private let items: [SMBEntry]
    private var activeIndex: Int
    private let layout = ThumbnailScrubberLayout()
    private var collectionView: UICollectionView!

    var serverResolver: ((UUID) -> SMBServer?)?
    var onScrubIndex: ((Int) -> Void)?
    var onScrubSettled: ((Int) -> Void)?
    var onTapIndex: ((Int) -> Void)?

    private var lastKnownWidth: CGFloat = 0
    private var isUserScrubbing = false
    private var isProgrammaticScroll = false
    private var settleWorkItem: DispatchWorkItem?
    private var prefetchTasks: [IndexPath: Task<Void, Never>] = [:]
    private let selectionHaptic = UISelectionFeedbackGenerator()
    private let tapHaptic = UIImpactFeedbackGenerator(style: .light)

    init(items: [SMBEntry], initialIndex: Int) {
        self.items = items
        self.activeIndex = min(max(initialIndex, 0), max(items.count - 1, 0))
        super.init(frame: .zero)
        backgroundColor = .clear
        layout.activeIndex = self.activeIndex

        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.backgroundColor = .clear
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.showsVerticalScrollIndicator = false
        collectionView.alwaysBounceHorizontal = true
        collectionView.decelerationRate = .normal
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.prefetchDataSource = self
        collectionView.register(ScrubberThumbCell.self, forCellWithReuseIdentifier: ScrubberThumbCell.reuseID)
        addSubview(collectionView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        settleWorkItem?.cancel()
        cancelAllPrefetches()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        collectionView.frame = bounds
        let width = bounds.width
        guard width > 0, abs(width - lastKnownWidth) > 0.5 else { return }
        lastKnownWidth = width

        let sideInset = max(0, width / 2.0 - ThumbnailScrubberLayout.activeCenterOffset)
        isProgrammaticScroll = true
        collectionView.contentInset = UIEdgeInsets(top: 0, left: sideInset, bottom: 0, right: sideInset)
        collectionView.setContentOffset(targetOffset(for: activeIndex), animated: false)
        isProgrammaticScroll = false
    }

    func syncExternalIndex(_ index: Int, animated: Bool) {
        guard !isUserScrubbing, !collectionView.isDragging, !collectionView.isDecelerating else { return }
        let clamped = min(max(index, 0), max(items.count - 1, 0))
        guard clamped != activeIndex else { return }

        let oldIndex = activeIndex
        activeIndex = clamped
        layout.activeIndex = clamped

        isProgrammaticScroll = true
        let applyUpdate = {
            self.layout.invalidateLayout()
            self.collectionView.layoutIfNeeded()
            self.updateActiveAppearance(oldIndex: oldIndex, newIndex: clamped)
            self.collectionView.setContentOffset(self.targetOffset(for: clamped), animated: false)
        }

        if animated && lastKnownWidth > 0 {
            UIView.animate(
                withDuration: 0.24,
                delay: 0,
                options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState],
                animations: applyUpdate
            ) { _ in
                self.isProgrammaticScroll = false
            }
        } else {
            applyUpdate()
            isProgrammaticScroll = false
        }
    }

    private func targetOffset(for index: Int) -> CGPoint {
        let x = CGFloat(index) * ThumbnailScrubberLayout.inactiveStride - collectionView.contentInset.left
        return CGPoint(x: x, y: 0)
    }

    private func centeredIndex(for offsetX: CGFloat) -> Int {
        guard !items.isEmpty else { return 0 }
        let raw = (offsetX + collectionView.contentInset.left) / ThumbnailScrubberLayout.inactiveStride
        return min(max(Int(round(raw)), 0), items.count - 1)
    }

    private func updateActiveAppearance(oldIndex: Int, newIndex: Int) {
        if let oldCell = collectionView.cellForItem(at: IndexPath(item: oldIndex, section: 0)) as? ScrubberThumbCell {
            oldCell.setActive(false)
        }
        if let newCell = collectionView.cellForItem(at: IndexPath(item: newIndex, section: 0)) as? ScrubberThumbCell {
            newCell.setActive(true)
        }
    }

    private func scheduleDebouncedSettle(for index: Int) {
        settleWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.activeIndex == index else { return }
            self.onScrubSettled?(index)
        }
        settleWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: work)
    }

    private func finishScrubbing() {
        settleWorkItem?.cancel()
        settleWorkItem = nil
        isUserScrubbing = false
        let finalIdx = centeredIndex(for: collectionView.contentOffset.x)
        if finalIdx != activeIndex {
            let old = activeIndex
            activeIndex = finalIdx
            layout.activeIndex = finalIdx
            layout.invalidateLayout()
            updateActiveAppearance(oldIndex: old, newIndex: finalIdx)
            onScrubIndex?(finalIdx)
        }
        onScrubSettled?(activeIndex)
    }

    private func cancelAllPrefetches() {
        for task in prefetchTasks.values {
            task.cancel()
        }
        prefetchTasks.removeAll()
    }
}

// MARK: - DataSource & Delegate

extension ThumbnailScrubberStrip: UICollectionViewDataSource, UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        items.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: ScrubberThumbCell.reuseID,
            for: indexPath
        ) as! ScrubberThumbCell
        let entry = items[indexPath.item]
        let server = serverResolver?(entry.serverID)
        cell.configure(entry: entry, server: server, isActive: indexPath.item == activeIndex)
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        let idx = indexPath.item
        guard items.indices.contains(idx) else { return }
        settleWorkItem?.cancel()
        isUserScrubbing = false
        tapHaptic.impactOccurred()

        let oldIndex = activeIndex
        activeIndex = idx
        layout.activeIndex = idx

        isProgrammaticScroll = true
        UIView.animate(
            withDuration: 0.22,
            delay: 0,
            options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState]
        ) {
            self.layout.invalidateLayout()
            self.collectionView.layoutIfNeeded()
            self.updateActiveAppearance(oldIndex: oldIndex, newIndex: idx)
            self.collectionView.setContentOffset(self.targetOffset(for: idx), animated: false)
        } completion: { _ in
            self.isProgrammaticScroll = false
        }

        onTapIndex?(idx)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        settleWorkItem?.cancel()
        isProgrammaticScroll = false
        isUserScrubbing = true
        selectionHaptic.prepare()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isProgrammaticScroll, (isUserScrubbing || scrollView.isDragging || scrollView.isDecelerating) else {
            return
        }
        let nextIdx = centeredIndex(for: scrollView.contentOffset.x)
        guard nextIdx != activeIndex else { return }

        let oldIndex = activeIndex
        activeIndex = nextIdx
        layout.activeIndex = nextIdx
        layout.invalidateLayout()
        updateActiveAppearance(oldIndex: oldIndex, newIndex: nextIdx)
        selectionHaptic.selectionChanged()

        onScrubIndex?(nextIdx)
        // If user pauses finger on an item while dragging slowly, load full-res after brief pause
        scheduleDebouncedSettle(for: nextIdx)
    }

    func scrollViewWillEndDragging(
        _ scrollView: UIScrollView,
        withVelocity velocity: CGPoint,
        targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
        let targetIdx = centeredIndex(for: targetContentOffset.pointee.x)
        targetContentOffset.pointee.x = targetOffset(for: targetIdx).x
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            finishScrubbing()
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        finishScrubbing()
    }
}

// MARK: - Prefetching

extension ThumbnailScrubberStrip: UICollectionViewDataSourcePrefetching {
    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        for indexPath in indexPaths {
            guard prefetchTasks[indexPath] == nil, items.indices.contains(indexPath.item) else { continue }
            let entry = items[indexPath.item]
            if MediaPipeline.shared.cachedMemoryThumbnail(for: entry) != nil { continue }
            let server = serverResolver?(entry.serverID)
            prefetchTasks[indexPath] = Task.detached(priority: .utility) {
                _ = try? await MediaPipeline.shared.thumbnail(for: entry, server: server, priority: .low)
            }
        }
    }

    func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        for indexPath in indexPaths {
            prefetchTasks.removeValue(forKey: indexPath)?.cancel()
        }
    }
}

// MARK: - Scrubber Thumbnail Cell

private final class ScrubberThumbCell: UICollectionViewCell {
    static let reuseID = "ScrubberThumbCell"

    private let imageView = UIImageView()
    private let gifDot = UIView()
    private var loadTask: Task<Void, Never>?
    private var currentKey: String?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = UIColor.white.withAlphaComponent(0.14)
        contentView.layer.masksToBounds = true
        contentView.layer.cornerRadius = 3

        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.frame = contentView.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(imageView)

        gifDot.backgroundColor = UIColor.systemBlue
        gifDot.layer.cornerRadius = 2.5
        gifDot.layer.borderColor = UIColor.white.cgColor
        gifDot.layer.borderWidth = 0.75
        gifDot.translatesAutoresizingMaskIntoConstraints = false
        gifDot.isHidden = true
        contentView.addSubview(gifDot)

        NSLayoutConstraint.activate([
            gifDot.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -3),
            gifDot.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -3),
            gifDot.widthAnchor.constraint(equalToConstant: 5),
            gifDot.heightAnchor.constraint(equalToConstant: 5)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        loadTask?.cancel()
        loadTask = nil
        currentKey = nil
        imageView.image = nil
        gifDot.isHidden = true
        setActive(false)
    }

    func setActive(_ active: Bool) {
        contentView.layer.cornerRadius = active ? 4.5 : 3
        contentView.layer.borderWidth = active ? 1.5 : 0
        contentView.layer.borderColor = active ? UIColor.white.cgColor : nil
        imageView.alpha = active ? 1.0 : 0.76
    }

    func configure(entry: SMBEntry, server: SMBServer?, isActive: Bool) {
        setActive(isActive)
        gifDot.isHidden = !entry.isGIF

        let key = entry.thumbnailCacheKey
        if currentKey == key && imageView.image != nil {
            return
        }

        loadTask?.cancel()
        currentKey = key

        if let cached = MediaPipeline.shared.cachedMemoryThumbnail(for: entry) {
            imageView.image = cached
            return
        }

        imageView.image = nil
        loadTask = Task { [weak self] in
            let image = try? await MediaPipeline.shared.thumbnail(for: entry, server: server, priority: .low)
            guard !Task.isCancelled, let self, self.currentKey == key else { return }
            self.imageView.image = image
        }
    }
}
