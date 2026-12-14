import Foundation
import Observation
import Photos
import UIKit

/// One recent photo in the add-to-chat strip. The thumbnail fills in
/// asynchronously; until it does the tile draws a placeholder, matching the
/// official `RecentPhotoThumbnail` (`Color.overlay(Image?)`).
struct RecentPhoto: Identifiable, Equatable {
    let id: String
    let asset: PHAsset
    var thumbnail: UIImage?

    static func == (lhs: RecentPhoto, rhs: RecentPhoto) -> Bool { lhs.id == rhs.id }
}

private enum RecentPhotoConstants {
    static let limit = 12
    static let thumbnailPixelSize = 240
}

/// App-lifetime read model for the add-to-chat photo strip.
///
/// The official composer keeps `PhotoLibraryAccess` in the SwiftUI environment
/// at scene scope, caches the resolved assets in `assetsById`, and registers a
/// `PHPhotoLibraryChangeObserver` (`ClaudeComposer.LibraryObserver`) so an open
/// strip picks up a new screenshot as soon as it lands in the library.
///
/// Afield mirrors that shape with one instance injected from `AfieldApp`:
/// a single newest-first fetch, thumbnails cached across sheet presentations,
/// and a change observer that re-reads the newest assets while access is
/// granted. A sheet reopen therefore shows the same photos immediately instead
/// of fetching again, and a screenshot taken while the sheet is open appears
/// without dismissing it.
@MainActor @Observable
final class RecentPhotosLoader {
    private(set) var items: [RecentPhoto] = []
    private(set) var status: PHAuthorizationStatus = .notDetermined
    private(set) var isLoading = false

    @ObservationIgnored private var limit = RecentPhotoConstants.limit
    @ObservationIgnored private var libraryObserver: LibraryChangeObserver?
    @ObservationIgnored private var cachedThumbnails: [String: UIImage] = [:]
    @ObservationIgnored private var thumbnailRequests: Set<String> = []
    /// Created on first use: making it touches PhotoKit, which a launch that
    /// never opens the sheet should not pay for.
    @ObservationIgnored private var cachingManager: PHCachingImageManager?
    private var imageManager: PHCachingImageManager {
        if let cachingManager { return cachingManager }
        let manager = PHCachingImageManager()
        cachingManager = manager
        return manager
    }
    /// Drops a fetch that a newer one overtook (a library change landing
    /// while the sheet's own load is still reading).
    @ObservationIgnored private var fetchGeneration = 0

    /// Warms the strip off the critical path when access was already granted.
    /// Deliberately does not ask for permission: the system prompt belongs to
    /// the add-to-chat sheet. Called from the app scene a moment after launch,
    /// never from the composer's mount (d62990d32: a 222 ms main-thread stall
    /// on session open came from fetching PHAssets there synchronously).
    func preload(limit: Int = RecentPhotoConstants.limit) async {
        let granted = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        status = granted
        guard granted == .authorized || granted == .limited, items.isEmpty else { return }
        await refresh(limit: limit)
    }

    /// Sheet entry point: asks once when needed, then reuses the shared cache.
    /// The sheet is already on screen while this runs; nothing here blocks
    /// its presentation.
    func load(limit: Int = RecentPhotoConstants.limit) async {
        var granted = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if granted == .notDetermined {
            granted = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        status = granted
        guard granted == .authorized || granted == .limited else {
            items = []
            return
        }
        await refresh(limit: limit)
    }

    /// Re-reads the newest assets off the main thread; the thumbnails that
    /// were already decoded stay in `cachedThumbnails`.
    private func refresh(limit: Int) async {
        self.limit = limit
        guard !isLoading else { return }
        isLoading = items.isEmpty
        defer { isLoading = false }

        await startObserving()
        await rebuildItems()
    }

    /// PhotoKit's fetch is a synchronous XPC into PhotoLibraryServices (the
    /// 222 ms stack in d62990d32), so it runs detached; only the 12-item
    /// assignment comes back to the main actor, and not even that when the
    /// newest assets did not change.
    private func rebuildItems() async {
        fetchGeneration += 1
        let generation = fetchGeneration
        let limit = self.limit
        let assets = await Task.detached(priority: .userInitiated) {
            Self.fetchRecentAssets(limit: limit)
        }.value
        guard generation == fetchGeneration else { return }
        let ids = assets.map(\.localIdentifier)
        guard ids != items.map(\.id) else { return }
        let kept = Set(ids)
        cachedThumbnails = cachedThumbnails.filter { kept.contains($0.key) }
        items = assets.map { asset in
            RecentPhoto(id: asset.localIdentifier,
                        asset: asset,
                        thumbnail: cachedThumbnails[asset.localIdentifier])
        }
        loadMissingThumbnails()
    }

    // MARK: - Library changes

    private func startObserving() async {
        guard libraryObserver == nil else { return }
        let onUpdate: @MainActor () -> Void = { [weak self] in
            guard let self, !self.isLoading else { return }
            guard self.status == .authorized || self.status == .limited else { return }
            Task { await self.rebuildItems() }
        }
        // Registering talks to the photo library daemon too; keep it off main.
        libraryObserver = await Task.detached(priority: .userInitiated) {
            LibraryChangeObserver(onUpdate: onUpdate)
        }.value
    }

    // MARK: - Thumbnails

    /// The system's caching manager with opportunistic delivery, as Photos
    /// and Messages strips do: a fast low-resolution frame lands first, the
    /// sharp one replaces it, and PhotoKit decodes both off the main thread.
    private func loadMissingThumbnails() {
        let missing = items.filter {
            cachedThumbnails[$0.id] == nil && !thumbnailRequests.contains($0.id)
        }
        guard !missing.isEmpty else { return }
        let size = Self.thumbnailSize
        let options = Self.thumbnailOptions()
        imageManager.startCachingImages(for: missing.map(\.asset), targetSize: size,
                                        contentMode: .aspectFill, options: options)
        for item in missing {
            let id = item.id
            thumbnailRequests.insert(id)
            imageManager.requestImage(for: item.asset, targetSize: size,
                                      contentMode: .aspectFill, options: options) { [weak self] image, info in
                let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if !isDegraded { self.thumbnailRequests.remove(id) }
                    guard let image else { return }
                    // A degraded frame never overwrites a sharp one already in.
                    if isDegraded, self.cachedThumbnails[id] != nil { return }
                    if !isDegraded { self.cachedThumbnails[id] = image }
                    self.apply(image, to: id)
                }
            }
        }
    }

    private func apply(_ image: UIImage?, to id: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].thumbnail = image
    }

    private nonisolated static var thumbnailSize: CGSize {
        CGSize(width: RecentPhotoConstants.thumbnailPixelSize,
               height: RecentPhotoConstants.thumbnailPixelSize)
    }

    private nonisolated static func thumbnailOptions() -> PHImageRequestOptions {
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        return options
    }

    private nonisolated static func fetchRecentAssets(limit: Int) -> [PHAsset] {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = limit
        let result = PHAsset.fetchAssets(with: .image, options: options)
        var assets: [PHAsset] = []
        assets.reserveCapacity(result.count)
        result.enumerateObjects { asset, _, _ in assets.append(asset) }
        return assets
    }

    /// The original bytes for a picked thumbnail. Network access is allowed so
    /// iCloud-only assets still resolve.
    func imageData(for item: RecentPhoto) async -> Data? {
        await withCheckedContinuation { continuation in
            let request = PHImageRequestOptions()
            request.isNetworkAccessAllowed = true
            request.deliveryMode = .highQualityFormat
            PHImageManager.default().requestImageDataAndOrientation(for: item.asset, options: request) { data, _, _, _ in
                continuation.resume(returning: data)
            }
        }
    }
}

/// `PHPhotoLibraryChangeObserver` is an Objective-C protocol, so its callback
/// lives outside the observable model. This mirrors the official split between
/// `PhotoLibraryAccess` and `LibraryObserver`.
private final class LibraryChangeObserver: NSObject, PHPhotoLibraryChangeObserver {
    private let onUpdate: @MainActor () -> Void

    /// Nonisolated so `RecentPhotosLoader` can register from a detached task.
    nonisolated init(onUpdate: @escaping @MainActor () -> Void) {
        self.onUpdate = onUpdate
        super.init()
        PHPhotoLibrary.shared().register(self)
    }

    deinit {
        PHPhotoLibrary.shared().unregisterChangeObserver(self)
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in
            self?.onUpdate()
        }
    }
}
