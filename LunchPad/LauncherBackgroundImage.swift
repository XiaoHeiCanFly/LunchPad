import AppKit
import Combine
import ImageIO
import UniformTypeIdentifiers

@MainActor
final class LauncherBackgroundImage: ObservableObject {
    @Published private(set) var isImporting = false
    @Published private var selection: Selection?

    private struct Selection {
        let url: URL
        let name: String
    }

    var url: URL? { selection?.url }
    var name: String? { selection?.name }

    private static let preferenceKey = "launcher-background-image"
    private let directory: URL
    private let defaults: UserDefaults

    init(
        directory: URL = .applicationSupportDirectory.appending(path: "LunchPad/Background"),
        defaults: UserDefaults = .standard
    ) {
        self.directory = directory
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
        defaults.set(["id": id, "name": name], forKey: Self.preferenceKey)
        selection = Selection(url: destination, name: name)
        if let previous { try? FileManager.default.removeItem(at: previous) }
    }

    func useSystemWallpaper() {
        guard !isImporting, let previous = url else { return }
        defaults.removeObject(forKey: Self.preferenceKey)
        selection = nil
        try? FileManager.default.removeItem(at: previous)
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
