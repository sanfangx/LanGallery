import SwiftUI
import UIKit

// MARK: - SwiftUI Bridge for High-Performance UIKit Collection View

struct MediaGridCollectionView: UIViewControllerRepresentable {
    let folders: [SMBEntry]
    /// Keyed by `folder.id`.
    let folderCovers: [String: SMBEntry]
    /// Keyed by `folder.id`.
    let folderChildCounts: [String: Int]
    let mediaItems: [SMBEntry]
    let favoriteIDs: Set<String>
    let serverResolver: (UUID) -> SMBServer?
    @Binding var columns: Int

    let onSelectFolder: (SMBEntry) -> Void
    let onSelectMedia: (Int, SMBEntry) -> Void
    let onToggleFavorite: (SMBEntry) -> Void
    let onSaveMedia: (SMBEntry) -> Void
    let onRefresh: (() async -> Void)?

    func makeUIViewController(context: Context) -> MediaGridViewController {
        let vc = MediaGridViewController(initialColumns: columns)
        vc.serverResolver = serverResolver
        vc.onSelectFolder = onSelectFolder
        vc.onSelectMedia = onSelectMedia
        vc.onToggleFavorite = onToggleFavorite
        vc.onSaveMedia = onSaveMedia
        vc.onRefresh = onRefresh
        vc.onColumnsChanged = { newCols in
            if columns != newCols {
                columns = newCols
            }
        }
        return vc
    }

    func updateUIViewController(_ uiViewController: MediaGridViewController, context: Context) {
        uiViewController.serverResolver = serverResolver
        uiViewController.onSelectFolder = onSelectFolder
        uiViewController.onSelectMedia = onSelectMedia
        uiViewController.onToggleFavorite = onToggleFavorite
        uiViewController.onSaveMedia = onSaveMedia
        uiViewController.onRefresh = onRefresh

        uiViewController.updateColumns(columns, animated: true)
        uiViewController.applyData(
            folders: folders,
            folderCovers: folderCovers,
            folderChildCounts: folderChildCounts,
            mediaItems: mediaItems,
            favoriteIDs: favoriteIDs
        )
    }
}

// MARK: - UIKit CollectionView Controller (120Hz Virtualized Grid + Pinch-to-Zoom Columns)

final class MediaGridViewController: UIViewController {
    private enum Section: Int, CaseIterable {
        case folders
        case media
    }

    private enum GridItem: Hashable {
        case folder(SMBEntry)
        case media(SMBEntry)
    }

    var serverResolver: ((UUID) -> SMBServer?)?
    var onSelectFolder: ((SMBEntry) -> Void)?
    var onSelectMedia: ((Int, SMBEntry) -> Void)?
    var onToggleFavorite: ((SMBEntry) -> Void)?
    var onSaveMedia: ((SMBEntry) -> Void)?
    var onRefresh: (() async -> Void)?
    var onColumnsChanged: ((Int) -> Void)?

    private var columns: Int
    private var folders: [SMBEntry] = []
    private var folderCovers: [String: SMBEntry] = [:]
    private var folderChildCounts: [String: Int] = [:]
    private var mediaItems: [SMBEntry] = []
    private var favoriteIDs: Set<String> = []

    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Section, GridItem>!
    private var prefetchTasks: [IndexPath: Task<Void, Never>] = [:]
    private var lastFolderTapTime: TimeInterval = 0
    private var hasAppliedInitialSnapshot = false
    private var pinchCooldown = false
    private let haptic = UIImpactFeedbackGenerator(style: .light)

    init(initialColumns: Int) {
        self.columns = min(max(initialColumns, 2), 5)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: makeLayout(columns: columns))
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.backgroundColor = .systemBackground
        collectionView.alwaysBounceVertical = true
        collectionView.delegate = self
        collectionView.prefetchDataSource = self
        collectionView.keyboardDismissMode = .onDrag

        collectionView.register(FolderCardCell.self, forCellWithReuseIdentifier: FolderCardCell.reuseID)
        collectionView.register(MediaThumbCell.self, forCellWithReuseIdentifier: MediaThumbCell.reuseID)

        if onRefresh != nil {
            let refresh = UIRefreshControl()
            refresh.addTarget(self, action: #selector(handlePullToRefresh(_:)), for: .valueChanged)
            collectionView.refreshControl = refresh
        }

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        collectionView.addGestureRecognizer(pinch)

        view.addSubview(collectionView)
        configureDataSource()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        cancelAllPrefetches()
    }

    private func configureDataSource() {
        dataSource = UICollectionViewDiffableDataSource<Section, GridItem>(
            collectionView: collectionView
        ) { [weak self] collectionView, indexPath, item in
            guard let self else { return UICollectionViewCell() }
            switch item {
            case .folder(let folder):
                let cell = collectionView.dequeueReusableCell(
                    withReuseIdentifier: FolderCardCell.reuseID,
                    for: indexPath
                ) as! FolderCardCell
                let cover = self.folderCovers[folder.id]
                let count = self.folderChildCounts[folder.id]
                let server = self.serverResolver?(folder.serverID)
                let isFav = self.favoriteIDs.contains(folder.id)
                cell.configure(
                    folder: folder,
                    coverEntry: cover,
                    childCount: count,
                    server: server,
                    isFavorite: isFav
                )
                return cell

            case .media(let media):
                let cell = collectionView.dequeueReusableCell(
                    withReuseIdentifier: MediaThumbCell.reuseID,
                    for: indexPath
                ) as! MediaThumbCell
                let server = self.serverResolver?(media.serverID)
                let isFav = self.favoriteIDs.contains(media.id)
                cell.configure(entry: media, server: server, isFavorite: isFav)
                return cell
            }
        }
    }

    func applyData(
        folders: [SMBEntry],
        folderCovers: [String: SMBEntry],
        folderChildCounts: [String: Int],
        mediaItems: [SMBEntry],
        favoriteIDs: Set<String>
    ) {
        let listsUnchanged = hasAppliedInitialSnapshot
            && self.folders == folders
            && self.mediaItems == mediaItems

        let oldCovers = self.folderCovers
        let oldCounts = self.folderChildCounts
        let oldFavs = self.favoriteIDs

        if listsUnchanged
            && oldCovers == folderCovers
            && oldCounts == folderChildCounts
            && oldFavs == favoriteIDs {
            return
        }

        self.folders = folders
        self.folderCovers = folderCovers
        self.folderChildCounts = folderChildCounts
        self.mediaItems = mediaItems
        self.favoriteIDs = favoriteIDs
        self.hasAppliedInitialSnapshot = true

        let changedFavIDs = oldFavs.symmetricDifference(favoriteIDs)

        // Fast path: only covers, counts, or favorite badges changed (avoid rebuilding 10k snapshot!)
        if listsUnchanged {
            var toReconfigure: [GridItem] = []
            for folder in folders {
                if oldCovers[folder.id] != folderCovers[folder.id]
                    || oldCounts[folder.id] != folderChildCounts[folder.id]
                    || changedFavIDs.contains(folder.id) {
                    toReconfigure.append(.folder(folder))
                }
            }
            if !changedFavIDs.isEmpty {
                for item in mediaItems where changedFavIDs.contains(item.id) {
                    toReconfigure.append(.media(item))
                }
            }
            guard !toReconfigure.isEmpty else { return }
            var snapshot = dataSource.snapshot()
            snapshot.reconfigureItems(toReconfigure)
            dataSource.apply(snapshot, animatingDifferences: false)
            return
        }

        var snapshot = NSDiffableDataSourceSnapshot<Section, GridItem>()
        if !folders.isEmpty {
            snapshot.appendSections([.folders])
            snapshot.appendItems(folders.map { .folder($0) }, toSection: .folders)
        }
        if !mediaItems.isEmpty {
            snapshot.appendSections([.media])
            snapshot.appendItems(mediaItems.map { .media($0) }, toSection: .media)
        }

        var toReconfigure: [GridItem] = []
        for folder in folders {
            if oldCovers[folder.id] != folderCovers[folder.id]
                || oldCounts[folder.id] != folderChildCounts[folder.id]
                || changedFavIDs.contains(folder.id) {
                toReconfigure.append(.folder(folder))
            }
        }
        if !toReconfigure.isEmpty {
            snapshot.reconfigureItems(toReconfigure)
        }

        dataSource.apply(snapshot, animatingDifferences: false)
    }

    func updateColumns(_ newColumns: Int, animated: Bool) {
        let clamped = min(max(newColumns, 2), 5)
        guard clamped != columns else { return }
        columns = clamped
        guard isViewLoaded else { return }
        collectionView.setCollectionViewLayout(makeLayout(columns: clamped), animated: animated)
    }

    private func makeLayout(columns: Int) -> UICollectionViewCompositionalLayout {
        let config = UICollectionViewCompositionalLayoutConfiguration()
        config.interSectionSpacing = 12

        return UICollectionViewCompositionalLayout(sectionProvider: { [weak self] sectionIndex, env in
            guard let self,
                  let sectionKind = self.dataSource.sectionIdentifier(for: sectionIndex) else {
                return nil
            }
            switch sectionKind {
            case .folders:
                let folderCols = env.container.effectiveContentSize.width > 600 ? 4 : 2
                let itemSize = NSCollectionLayoutSize(
                    widthDimension: .fractionalWidth(1.0 / CGFloat(folderCols)),
                    heightDimension: .absolute(126)
                )
                let item = NSCollectionLayoutItem(layoutSize: itemSize)
                item.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 5, bottom: 5, trailing: 5)

                let groupSize = NSCollectionLayoutSize(
                    widthDimension: .fractionalWidth(1.0),
                    heightDimension: .absolute(126)
                )
                let group = NSCollectionLayoutGroup.horizontal(layoutSize: groupSize, repeatingSubitem: item, count: folderCols)

                let section = NSCollectionLayoutSection(group: group)
                section.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 11, bottom: 4, trailing: 11)
                return section

            case .media:
                let spacing: CGFloat = 2
                let width = env.container.effectiveContentSize.width
                let effectiveCols = width > 700 ? min(columns + 2, 7) : columns
                let itemSide = floor((width - spacing * CGFloat(effectiveCols - 1)) / CGFloat(effectiveCols))
                let itemSize = NSCollectionLayoutSize(
                    widthDimension: .fractionalWidth(1.0 / CGFloat(effectiveCols)),
                    heightDimension: .absolute(itemSide)
                )
                let item = NSCollectionLayoutItem(layoutSize: itemSize)
                item.contentInsets = NSDirectionalEdgeInsets(top: 1, leading: 1, bottom: 1, trailing: 1)

                let groupSize = NSCollectionLayoutSize(
                    widthDimension: .fractionalWidth(1.0),
                    heightDimension: .absolute(itemSide)
                )
                let group = NSCollectionLayoutGroup.horizontal(layoutSize: groupSize, repeatingSubitem: item, count: effectiveCols)

                let section = NSCollectionLayoutSection(group: group)
                section.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 0, bottom: 24, trailing: 0)
                return section
            }
        }, configuration: config)
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            pinchCooldown = false
            haptic.prepare()
        case .changed:
            guard !pinchCooldown else { return }
            if gesture.scale > 1.24 && columns > 2 {
                pinchCooldown = true
                let next = columns - 1
                haptic.impactOccurred()
                updateColumns(next, animated: true)
                onColumnsChanged?(next)
            } else if gesture.scale < 0.78 && columns < 5 {
                pinchCooldown = true
                let next = columns + 1
                haptic.impactOccurred()
                updateColumns(next, animated: true)
                onColumnsChanged?(next)
            }
        case .ended, .cancelled, .failed:
            pinchCooldown = false
        default:
            break
        }
    }

    @objc private func handlePullToRefresh(_ sender: UIRefreshControl) {
        guard let onRefresh else {
            sender.endRefreshing()
            return
        }
        Task { @MainActor in
            await onRefresh()
            sender.endRefreshing()
        }
    }

    private func cancelAllPrefetches() {
        for task in prefetchTasks.values {
            task.cancel()
        }
        prefetchTasks.removeAll()
    }
}

// MARK: - Delegate & Context Menu (Folders & Media)

extension MediaGridViewController: UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let item = dataSource.itemIdentifier(for: indexPath) else { return }
        switch item {
        case .folder(let folder):
            let now = CACurrentMediaTime()
            guard now - lastFolderTapTime > 0.35 else { return }
            lastFolderTapTime = now
            onSelectFolder?(folder)
        case .media(let media):
            if let idx = mediaItems.firstIndex(of: media) {
                onSelectMedia?(idx, media)
            }
        }
    }

    func collectionView(
        _ collectionView: UICollectionView,
        contextMenuConfigurationForItemAt indexPath: IndexPath,
        point: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let item = dataSource.itemIdentifier(for: indexPath) else {
            return nil
        }

        switch item {
        case .folder(let folder):
            let isFav = favoriteIDs.contains(folder.id)
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                let openAction = UIAction(title: "打开文件夹", image: UIImage(systemName: "folder")) { _ in
                    self?.onSelectFolder?(folder)
                }
                let favAction = UIAction(
                    title: isFav ? "取消收藏文件夹" : "收藏文件夹",
                    image: UIImage(systemName: isFav ? "heart.slash" : "heart")
                ) { _ in
                    self?.onToggleFavorite?(folder)
                }
                return UIMenu(title: folder.name, children: [openAction, favAction])
            }

        case .media(let media):
            let isFav = favoriteIDs.contains(media.id)
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                let openAction = UIAction(title: "查看大图", image: UIImage(systemName: "arrow.up.left.and.arrow.down.right")) { _ in
                    if let idx = self?.mediaItems.firstIndex(of: media) {
                        self?.onSelectMedia?(idx, media)
                    }
                }
                let favAction = UIAction(
                    title: isFav ? "取消收藏" : "加入收藏",
                    image: UIImage(systemName: isFav ? "heart.slash" : "heart")
                ) { _ in
                    self?.onToggleFavorite?(media)
                }
                let saveAction = UIAction(
                    title: media.isGIF ? "保存 GIF 到相册" : "保存原图到相册",
                    image: UIImage(systemName: "square.and.arrow.down")
                ) { _ in
                    self?.onSaveMedia?(media)
                }
                return UIMenu(title: media.name, children: [openAction, favAction, saveAction])
            }
        }
    }
}

// MARK: - Prefetching (Folder Covers at High Priority, Media at Low Priority)

extension MediaGridViewController: UICollectionViewDataSourcePrefetching {
    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        for indexPath in indexPaths {
            guard prefetchTasks[indexPath] == nil,
                  let item = dataSource.itemIdentifier(for: indexPath) else {
                continue
            }
            switch item {
            case .folder(let folder):
                guard let cover = folderCovers[folder.id],
                      MediaPipeline.shared.cachedMemoryThumbnail(for: cover) == nil else {
                    continue
                }
                let server = serverResolver?(cover.serverID)
                prefetchTasks[indexPath] = Task.detached(priority: .userInitiated) {
                    _ = try? await MediaPipeline.shared.thumbnail(for: cover, server: server, priority: .high)
                }

            case .media(let media):
                if MediaPipeline.shared.cachedMemoryThumbnail(for: media) != nil {
                    continue
                }
                let server = serverResolver?(media.serverID)
                prefetchTasks[indexPath] = Task.detached(priority: .utility) {
                    _ = try? await MediaPipeline.shared.thumbnail(for: media, server: server, priority: .low)
                }
            }
        }
    }

    func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        for indexPath in indexPaths {
            prefetchTasks.removeValue(forKey: indexPath)?.cancel()
        }
    }
}

// MARK: - Subfolder Card Cell (High-Priority Cover + Favorite Heart Badge)

private final class FolderCardCell: UICollectionViewCell {
    static let reuseID = "FolderCardCell"

    private let coverImageView = UIImageView()
    private let fallbackIconView = UIImageView()
    private let gradientLayer = CAGradientLayer()
    private let titleLabel = UILabel()
    private let countLabel = UILabel()
    private let favBadgeBg = UIView()
    private let favIcon = UIImageView()
    private var loadTask: Task<Void, Never>?
    private var currentCoverKey: String?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.layer.cornerRadius = 14
        contentView.layer.masksToBounds = true
        contentView.backgroundColor = .secondarySystemGroupedBackground

        coverImageView.contentMode = .scaleAspectFill
        coverImageView.clipsToBounds = true
        coverImageView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(coverImageView)

        fallbackIconView.image = UIImage(systemName: "folder.fill")
        fallbackIconView.tintColor = .systemBlue.withAlphaComponent(0.75)
        fallbackIconView.contentMode = .scaleAspectFit
        fallbackIconView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(fallbackIconView)

        gradientLayer.colors = [
            UIColor.clear.cgColor,
            UIColor.black.withAlphaComponent(0.72).cgColor
        ]
        gradientLayer.locations = [0.35, 1.0]
        contentView.layer.addSublayer(gradientLayer)

        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(titleLabel)

        countLabel.font = .systemFont(ofSize: 11, weight: .medium)
        countLabel.textColor = UIColor.white.withAlphaComponent(0.85)
        countLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(countLabel)

        favBadgeBg.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        favBadgeBg.layer.cornerRadius = 12
        favBadgeBg.translatesAutoresizingMaskIntoConstraints = false
        favBadgeBg.isHidden = true
        contentView.addSubview(favBadgeBg)

        favIcon.image = UIImage(systemName: "heart.fill")
        favIcon.tintColor = .systemRed
        favIcon.contentMode = .scaleAspectFit
        favIcon.translatesAutoresizingMaskIntoConstraints = false
        favBadgeBg.addSubview(favIcon)

        NSLayoutConstraint.activate([
            coverImageView.topAnchor.constraint(equalTo: contentView.topAnchor),
            coverImageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            coverImageView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            coverImageView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            fallbackIconView.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            fallbackIconView.centerYAnchor.constraint(equalTo: contentView.centerYAnchor, constant: -14),
            fallbackIconView.widthAnchor.constraint(equalToConstant: 44),
            fallbackIconView.heightAnchor.constraint(equalToConstant: 44),

            favBadgeBg.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 8),
            favBadgeBg.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -8),
            favBadgeBg.widthAnchor.constraint(equalToConstant: 24),
            favBadgeBg.heightAnchor.constraint(equalToConstant: 24),

            favIcon.centerXAnchor.constraint(equalTo: favBadgeBg.centerXAnchor),
            favIcon.centerYAnchor.constraint(equalTo: favBadgeBg.centerYAnchor),
            favIcon.widthAnchor.constraint(equalToConstant: 13),
            favIcon.heightAnchor.constraint(equalToConstant: 13),

            countLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 10),
            countLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -10),
            countLabel.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),

            titleLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 10),
            titleLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -10),
            titleLabel.bottomAnchor.constraint(equalTo: countLabel.topAnchor, constant: -1)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        gradientLayer.frame = contentView.bounds
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        loadTask?.cancel()
        loadTask = nil
        currentCoverKey = nil
        coverImageView.image = nil
        fallbackIconView.isHidden = false
        favBadgeBg.isHidden = true
    }

    func configure(
        folder: SMBEntry,
        coverEntry: SMBEntry?,
        childCount: Int?,
        server: SMBServer?,
        isFavorite: Bool
    ) {
        titleLabel.text = folder.name
        favBadgeBg.isHidden = !isFavorite

        if let childCount {
            countLabel.text = "\(childCount) 项"
        } else {
            countLabel.text = "文件夹"
        }

        let newKey = coverEntry?.thumbnailCacheKey
        if currentCoverKey == newKey && coverImageView.image != nil {
            return
        }
        loadTask?.cancel()
        currentCoverKey = newKey

        guard let coverEntry else {
            coverImageView.image = nil
            fallbackIconView.isHidden = false
            return
        }

        if let cached = MediaPipeline.shared.cachedMemoryThumbnail(for: coverEntry) {
            coverImageView.image = cached
            fallbackIconView.isHidden = true
            return
        }

        coverImageView.image = nil
        fallbackIconView.isHidden = false
        // Always load folder cover at `.high` priority ahead of regular grid thumbnails
        loadTask = Task(priority: .userInitiated) { [weak self] in
            let image = try? await MediaPipeline.shared.thumbnail(
                for: coverEntry,
                server: server,
                priority: .high
            )
            guard !Task.isCancelled, let self, self.currentCoverKey == newKey else { return }
            if let image {
                UIView.transition(with: self.coverImageView, duration: 0.14, options: .transitionCrossDissolve) {
                    self.coverImageView.image = image
                }
                self.fallbackIconView.isHidden = true
            }
        }
    }
}

// MARK: - Media Thumbnail Grid Cell

private final class MediaThumbCell: UICollectionViewCell {
    static let reuseID = "MediaThumbCell"

    private let imageView = UIImageView()
    private let placeholderView = UIImageView()
    private let gifBadge = UILabel()
    private let favIcon = UIImageView()
    private var loadTask: Task<Void, Never>?
    private var currentKey: String?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .secondarySystemFill
        contentView.clipsToBounds = true

        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(imageView)

        placeholderView.image = UIImage(systemName: "photo")
        placeholderView.tintColor = .tertiaryLabel
        placeholderView.contentMode = .scaleAspectFit
        placeholderView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(placeholderView)

        gifBadge.text = "GIF"
        gifBadge.font = .systemFont(ofSize: 10, weight: .bold)
        gifBadge.textColor = .white
        gifBadge.textAlignment = .center
        gifBadge.backgroundColor = UIColor.black.withAlphaComponent(0.62)
        gifBadge.layer.cornerRadius = 5
        gifBadge.layer.masksToBounds = true
        gifBadge.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(gifBadge)

        favIcon.image = UIImage(systemName: "heart.fill")
        favIcon.tintColor = .systemRed
        favIcon.layer.shadowColor = UIColor.black.cgColor
        favIcon.layer.shadowOpacity = 0.45
        favIcon.layer.shadowRadius = 2
        favIcon.layer.shadowOffset = CGSize(width: 0, height: 1)
        favIcon.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(favIcon)

        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: contentView.topAnchor),
            imageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            placeholderView.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            placeholderView.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            placeholderView.widthAnchor.constraint(equalToConstant: 24),
            placeholderView.heightAnchor.constraint(equalToConstant: 24),

            gifBadge.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -5),
            gifBadge.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -5),
            gifBadge.widthAnchor.constraint(equalToConstant: 30),
            gifBadge.heightAnchor.constraint(equalToConstant: 17),

            favIcon.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 5),
            favIcon.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -5),
            favIcon.widthAnchor.constraint(equalToConstant: 14),
            favIcon.heightAnchor.constraint(equalToConstant: 14)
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
        placeholderView.isHidden = false
        gifBadge.isHidden = true
        favIcon.isHidden = true
    }

    func configure(entry: SMBEntry, server: SMBServer?, isFavorite: Bool) {
        gifBadge.isHidden = !entry.isGIF
        favIcon.isHidden = !isFavorite

        let key = entry.thumbnailCacheKey
        if currentKey == key && imageView.image != nil {
            return
        }

        loadTask?.cancel()
        currentKey = key

        // Synchronous L1 hit avoids any frame flicker during fast scrolling
        if let cached = MediaPipeline.shared.cachedMemoryThumbnail(for: entry) {
            imageView.image = cached
            placeholderView.isHidden = true
            return
        }

        imageView.image = nil
        placeholderView.isHidden = false

        loadTask = Task { [weak self] in
            let image = try? await MediaPipeline.shared.thumbnail(for: entry, server: server, priority: .normal)
            guard !Task.isCancelled, let self, self.currentKey == key else { return }
            if let image {
                UIView.transition(with: self.imageView, duration: 0.14, options: .transitionCrossDissolve) {
                    self.imageView.image = image
                }
                self.placeholderView.isHidden = true
            }
        }
    }
}
