import AppKit
import MicroCAMCore
import QuickLookThumbnailing

@MainActor
final class LibraryModel: ObservableObject {
    /// Everything the panel shows, in its order: the current folder's
    /// captures, then "Other photos" (each part newest first). Selection,
    /// arrow keys and drag work across both.
    @Published private(set) var files: [URL] = []
    /// How many of `files` belong to the current folder; the rest are other photos.
    @Published private(set) var ownCount = 0
    var ownFiles: [URL] { Array(files.prefix(ownCount)) }
    var otherFiles: [URL] { Array(files.dropFirst(ownCount)) }
    /// Day groups of both parts, kept apart so a day never mixes them.
    var sections: [[URL]] {
        CaptureDays.group(ownFiles).map(\.files) + CaptureDays.group(otherFiles).map(\.files)
    }
    @Published var grid = GridSelection<URL>()
    var selection: Set<URL> { grid.selected }
    /// Selected files in list order (newest first).
    var selectedFiles: [URL] { files.filter(grid.selected.contains) }
    /// Frames of the tiles on screen, in the grid's space, for ↑ / ↓ (`GridNavigation`).
    var tileFrames: [URL: CGRect] = [:]

    private let cache: NSCache<NSURL, NSImage> = {
        let cache = NSCache<NSURL, NSImage>()
        cache.countLimit = 300
        return cache
    }()
    private var reloadTask: Task<Void, Never>?
    private var pendingSelection: URL?

    /// Selects `url` once the next reload lists it (a copy just saved).
    func selectAfterReload(_ url: URL) { pendingSelection = url }

    /// `others` lists the folders under "Other photos"; it runs off the main
    /// thread because it reads the storage root.
    func reload(folders: [URL], others: @escaping @Sendable () -> [URL] = { [] }) {
        reloadTask?.cancel()
        reloadTask = Task {
            let (own, other) = await Task.detached(priority: .utility) {
                (CaptureLibrary.captureFiles(in: folders), CaptureLibrary.captureFiles(in: others()))
            }.value
            guard !Task.isCancelled else { return }
            let found = own + other
            ownCount = own.count
            files = found
            grid.selected.formIntersection(found)
            if let anchor = grid.anchor, !found.contains(anchor) { grid.anchor = nil }
            if let url = pendingSelection, found.contains(url) {
                grid = GridSelection(selected: [url], anchor: url)
                pendingSelection = nil
            }
        }
    }

    /// A thumbnail already made for a tile, e.g. for the image of a drag.
    func cachedThumbnail(for url: URL) -> NSImage? { cache.object(forKey: url as NSURL) }

    func thumbnail(for url: URL) async -> NSImage? {
        if let cached = cache.object(forKey: url as NSURL) { return cached }
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 180, height: 135),
                                                   scale: NSScreen.main?.backingScaleFactor ?? 2,
                                                   representationTypes: .thumbnail)
        guard let representation = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
        else { return nil }
        let image = representation.nsImage
        cache.setObject(image, forKey: url as NSURL)
        return image
    }
}
