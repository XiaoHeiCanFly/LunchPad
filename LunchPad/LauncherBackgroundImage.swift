import AppKit
import Combine
import ImageIO
import UniformTypeIdentifiers

@MainActor
final class LauncherBackgroundImage: ObservableObject {
    @Published private(set) var isImporting = false
    @Published private var selection: Selection?
    @Published private var systemWallpapers: [CGDirectDisplayID: URL] = [:]
    private var wallpaperRefresh: Task<Void, Never>?
    private var wallpaperObserver: DispatchSourceFileSystemObject?

    private struct Selection {
        let url: URL
        let name: String
    }

    var url: URL? { selection?.url }
    var name: String? { selection?.name }

    private static let preferenceKey = "launcher-background-image"
    private let support: URL
    private var directory: URL { support.appending(path: "LunchPad/Background") }
    private let defaults: UserDefaults

    init(
        support: URL = .applicationSupportDirectory,
        defaults: UserDefaults = .standard
    ) {
        self.support = support
        self.defaults = defaults
        if let selection = defaults.dictionary(forKey: Self.preferenceKey),
           let id = (selection["id"] as? String).flatMap(UUID.init(uuidString:)),
           let name = selection["name"] as? String {
            let url = directory.appending(path: id.uuidString).appendingPathExtension("png")
            if FileManager.default.fileExists(atPath: url.path) {
                self.selection = Selection(url: url, name: name)
            }
        }
    }

    deinit {
        wallpaperObserver?.cancel()
        wallpaperRefresh?.cancel()
    }

    func importImage(from source: URL) async throws {
        guard !isImporting else { return }
        isImporting = true
        defer { isImporting = false }

        // Each import gets a fresh URL so cached renders of the previous
        // image cannot be reused, even when both files have the same name.
        let id = UUID().uuidString
        let directory = self.directory
        let destination = directory.appending(path: id).appendingPathExtension("png")
        try await Task.detached(priority: .userInitiated) {
            try Self.writeImage(from: source, to: destination, in: directory)
        }.value

        let previous = url
        let name = source.lastPathComponent
        wallpaperRefresh?.cancel()
        observeWallpaperChanges(in: nil)
        defaults.set(["id": id, "name": name], forKey: Self.preferenceKey)
        selection = Selection(url: destination, name: name)
        if let previous { try? FileManager.default.removeItem(at: previous) }
    }

    func useSystemWallpaper() {
        guard !isImporting, let previous = url else { return }
        defaults.removeObject(forKey: Self.preferenceKey)
        selection = nil
        refreshWallpapers()
        try? FileManager.default.removeItem(at: previous)
    }

    func systemWallpaperURL(for screen: NSScreen) -> URL? {
        if let id = screen.wallpaperDisplayID, let image = systemWallpapers[id] { return image }
        return NSWorkspace.shared.desktopImageURL(for: screen)
    }

    /// Reused panels don't get a new SwiftUI root on every presentation.
    /// Publish one warmed set of images for the backdrop, menu strip and preview.
    func refreshWallpapers() {
        let custom = url
        let radius = defaults.double(forKey: "background-blur-radius")
        let screens = NSScreen.screens.compactMap { screen -> (id: CGDirectDisplayID, size: CGSize, url: URL?)? in
            guard let id = screen.wallpaperDisplayID else { return nil }
            return (id, screen.frame.size, custom == nil ? NSWorkspace.shared.desktopImageURL(for: screen) : nil)
        }
        wallpaperRefresh?.cancel()
        wallpaperRefresh = Task.detached(priority: .userInitiated) { [weak self, support] in
            let cache = LauncherWallpaperCache.shared
            let needsFallback = custom == nil && screens.contains { HaoWallpaper.isPlaceholder($0.url) }
            let hao = needsFallback ? HaoWallpaper(support: support) : nil
            var images: [CGDirectDisplayID: URL] = [:]
            for (id, size, systemURL) in screens {
                guard !Task.isCancelled else { return }
                if let custom {
                    _ = cache.image(for: custom, screenSize: size, blurRadius: radius)
                    continue
                }
                // macOS can return its stock wallpaper for an extension even
                // when different images are visible on the two displays.
                if HaoWallpaper.isPlaceholder(systemURL), let image = hao?.desktopImage(for: id),
                   cache.image(for: image, screenSize: size, blurRadius: radius) != nil {
                    images[id] = image
                } else {
                    images[id] = systemURL
                    _ = cache.image(for: systemURL, screenSize: size, blurRadius: radius)
                }
            }
            guard custom == nil else { return }
            await self?.applyWallpapers(images, watch: hao?.directory)
        }
    }

    private func applyWallpapers(_ images: [CGDirectDisplayID: URL], watch directory: URL?) {
        guard !Task.isCancelled, url == nil else { return }
        observeWallpaperChanges(in: directory)
        if systemWallpapers != images { systemWallpapers = images }
    }

    // Hao rotates images by replacing presentation.json. Watch its parent
    // so the next atomic replacement is observed too, without polling.
    private func observeWallpaperChanges(in directory: URL?) {
        guard let directory else {
            wallpaperObserver?.cancel()
            wallpaperObserver = nil
            return
        }
        guard wallpaperObserver == nil else { return }
        let fd = open(directory.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: .write, queue: .main
        )
        source.setEventHandler { [weak self] in
            guard let self, self.url == nil else { return }
            self.refreshWallpapers()
        }
        source.setCancelHandler { close(fd) }
        wallpaperObserver = source
        source.resume()
    }

    nonisolated private static func writeImage(from sourceURL: URL, to destination: URL, in directory: URL) throws {
        let hasAccess = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if hasAccess { sourceURL.stopAccessingSecurityScopedResource() }
        }
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 3_840,
                  kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { throw ImportError.unreadableImage }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let writer = CGImageDestinationCreateWithURL(destination as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw ImportError.couldNotSave }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else {
            try? FileManager.default.removeItem(at: destination)
            throw ImportError.couldNotSave
        }
    }

    private enum ImportError: LocalizedError {
        case unreadableImage
        case couldNotSave

        var errorDescription: String? {
            switch self {
            case .unreadableImage: "无法读取这张图片，请选择另一张。"
            case .couldNotSave: "无法保存背景图片。"
            }
        }
    }
}

private extension NSScreen {
    var wallpaperDisplayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

/// Hao Wallpaper leaves its assets on disk after the user switches providers.
/// Only use its per-display desktop mapping while macOS selects the extension.
nonisolated private struct HaoWallpaper {
    let directory: URL
    private let desktops: [String: String]

    static func isPlaceholder(_ url: URL?) -> Bool {
        url == nil || url?.path == "/System/Library/CoreServices/DefaultDesktop.heic"
    }

    private struct Presentation: Decodable {
        let desktops: [String: String]
    }

    init?(support: URL) {
        let index = support.appending(path: "com.apple.wallpaper/Store/Index.plist")
        directory = support.appending(path: "com.haowallpaper.lockscreen")
        guard let data = try? Data(contentsOf: index),
              let store = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let settings = store["AllSpacesAndDisplays"] as? [String: Any],
              let desktop = (settings["Desktop"] ?? settings["Linked"]) as? [String: Any],
              let content = desktop["Content"] as? [String: Any],
              let choices = content["Choices"] as? [[String: Any]],
              choices.first?["Provider"] as? String == "com.haowallpaper.lockscreen.extension",
              let json = try? Data(contentsOf: directory.appending(path: "presentation.json")),
              let presentation = try? JSONDecoder().decode(Presentation.self, from: json) else { return nil }
        desktops = presentation.desktops
    }

    func desktopImage(for displayID: CGDirectDisplayID) -> URL? {
        let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue()
        let displayName = uuid.flatMap { desktops[CFUUIDCreateString(nil, $0) as String] }
        guard let name = displayName ?? desktops["default"],
              !name.isEmpty, name != ".", name != "..", !name.contains("/") else { return nil }
        return directory.appending(path: "assets").appending(component: name)
    }
}
