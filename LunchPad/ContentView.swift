import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Thread-safe wallpaper cache. Blur is expensive, so it is pre-computed off
/// the main thread; NSCache, ImageIO and Core Image are all safe to use from
/// any thread, so the cache itself is deliberately nonisolated.
nonisolated final class LauncherWallpaperCache: @unchecked Sendable {
    static let shared = LauncherWallpaperCache()

    private let cache = NSCache<NSString, NSImage>()

    private init() {
        cache.countLimit = 3
        cache.totalCostLimit = 24 * 1024 * 1024
    }

    func image(for url: URL?, screenSize: CGSize, blurRadius: CGFloat) -> NSImage? {
        guard let url else { return nil }
        // Retaining native 5K/6K wallpaper pixels only wastes memory without
        // improving visible detail (the image is blurred anyway).
        // A zero-blur backdrop must retain Retina detail. Blurred launcher
        // backgrounds can remain smaller because their high frequencies are
        // intentionally removed, but Exposé uses the sharp wallpaper.
        let requestedScale: CGFloat = blurRadius <= 0.5 ? 2 : 1
        let maximumPixelSize = min(
            blurRadius <= 0.5 ? 3_840 : 1_600,
            max(1_024, Int(max(screenSize.width, screenSize.height) * requestedScale))
        )
        let key = "\(url.path)#\(maximumPixelSize)#blur\(Int(blurRadius))" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [
            kCGImageSourceShouldCache: false
        ] as CFDictionary),
        let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary) else { return nil }
        let base = NSImage(cgImage: thumbnail, size: NSSize(width: thumbnail.width, height: thumbnail.height))
        guard blurRadius > 0.5 else {
            cache.setObject(base, forKey: key, cost: thumbnail.bytesPerRow * thumbnail.height)
            return base
        }
        // Pre-blur the wallpaper once so the backdrop never re-evaluates a
        // SwiftUI `.blur()` filter while a gesture is scaling the panels.
        let blurred = Self.gaussianBlur(base, radius: blurRadius)
        cache.setObject(blurred, forKey: key, cost: thumbnail.bytesPerRow * thumbnail.height)
        return blurred
    }

    /// Gaussian blur with clamped edges so the result keeps the input's exact
    /// extent — no transparent margins, no edge darkening.
    nonisolated private static func gaussianBlur(_ image: NSImage, radius: CGFloat) -> NSImage {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return image }
        let ciImage = CIImage(cgImage: cgImage)
        guard let filter = CIFilter(name: "CIGaussianBlur") else { return image }
        filter.setValue(ciImage.clampedToExtent(), forKey: kCIInputImageKey)
        filter.setValue(radius, forKey: kCIInputRadiusKey)
        guard let output = filter.outputImage else { return image }
        let context = CIContext(options: [.useSoftwareRenderer: false])
        guard let result = context.createCGImage(output, from: ciImage.extent) else { return image }
        return NSImage(cgImage: result, size: image.size)
    }
}

@MainActor
private final class ApplicationIconCache {
    static let shared = ApplicationIconCache()

    private let cache = NSCache<NSString, NSImage>()
    private let pixelSize = 192

    private init() {
        cache.countLimit = 256
        cache.totalCostLimit = 30 * 1024 * 1024
    }

    func image(for path: String) -> NSImage {
        let key = path as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let rendered = autoreleasepool { () -> NSImage in
            let source = NSWorkspace.shared.icon(forFile: path)
            guard let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pixelSize,
                pixelsHigh: pixelSize,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ) else { return source }
            bitmap.size = NSSize(width: pixelSize, height: pixelSize)
            NSGraphicsContext.saveGraphicsState()
            if let context = NSGraphicsContext(bitmapImageRep: bitmap) {
                NSGraphicsContext.current = context
                context.imageInterpolation = .high
                source.draw(
                    in: NSRect(x: 0, y: 0, width: pixelSize, height: pixelSize),
                    from: .zero,
                    operation: .sourceOver,
                    fraction: 1
                )
                context.flushGraphics()
            }
            NSGraphicsContext.restoreGraphicsState()
            let image = NSImage(size: NSSize(width: pixelSize, height: pixelSize))
            image.addRepresentation(bitmap)
            return image
        }
        cache.setObject(rendered, forKey: key, cost: pixelSize * pixelSize * 4)
        return rendered
    }
}

private struct LauncherGridMetrics: Equatable {
    let columns: Int
    let rows: Int
    let iconSize: CGFloat
    let cellWidth: CGFloat

    var pageSize: Int { columns * rows }
    var gridItems: [GridItem] {
        Array(repeating: GridItem(.flexible(minimum: 44), spacing: 14), count: columns)
    }
}

/// The page strip (HStack of per-page LazyVGrids) inside `pagedGrid`.
///
/// Its inputs — metrics, page width, height, content width — are stable while
/// the user swipes, so a finger-offset change on the wrapper does not re-run
/// this body (the offset is applied above it). The page slide itself is
/// animated here against `currentPage`; the finger rebound is animated on the
/// wrapper, giving a continuous release transition.
private struct PagesGrid: View {
    @EnvironmentObject private var store: LauncherStore
    @EnvironmentObject private var controller: LauncherController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The entries to page through. Passed in (rather than read from the
    /// store) so the full grid and the search-results grid can be two separate
    /// live views — see ContentView.body.
    let entries: [LauncherEntry]
    let metrics: LauncherGridMetrics
    let pageWidth: CGFloat
    let height: CGFloat
    let launcherContentWidth: CGFloat

    var body: some View {
        let fullGridHeight = CGFloat(metrics.rows) * (metrics.iconSize + 52)
            + CGFloat(max(0, metrics.rows - 1)) * 6
        let pages = entries.chunked(into: metrics.pageSize)
        HStack(spacing: 0) {
            ForEach(Array(pages.enumerated()), id: \.offset) { pageIndex, page in
                ZStack {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { controller.hide() }
                        // Dropping an app dragged out of a folder onto blank
                        // space places it at the end of the root grid.
                        .onDrop(
                            of: [UTType.fileURL, UTType.utf8PlainText],
                            delegate: RootBlankDropDelegate(store: store)
                        )

                    if abs(pageIndex - store.currentPage) <= 1 {
                        LazyVGrid(columns: metrics.gridItems, spacing: 6) {
                            ForEach(Array(page.enumerated()), id: \.element.id) { position, entry in
                                if let download = store.download(for: entry) {
                                    // Downloads are display-only: no drag, no
                                    // drop, no context menu — nothing that
                                    // could treat them like installed apps.
                                    DownloadTile(download: download, iconSize: metrics.iconSize)
                                } else {
                                    LauncherTile(
                                        entry: entry,
                                        iconSize: metrics.iconSize,
                                        tileWidth: metrics.cellWidth,
                                        store: store,
                                        controller: controller,
                                        isDragged: store.draggedEntryID == entry.id,
                                        isDragTarget: store.dragTargetID == entry.id && store.draggedEntryID != entry.id,
                                        isFolderCandidate: store.folderCandidateID == entry.id && store.draggedEntryID != entry.id,
                                        isSelected: store.selectedEntryID == entry.id,
                                        optionIsPressed: store.optionIsPressed,
                                        dragHoverProgress: store.draggedEntryID == entry.id
                                            ? store.folderHoverProgress
                                            : 0
                                    )
                                    .equatable()
                                }
                            }
                        }
                        .padding(.horizontal, 22)
                        // Reserve the height of a complete page even when the
                        // last page has fewer rows. Its first row then shares
                        // the same vertical origin as every other page.
                        .frame(
                            width: launcherContentWidth,
                            height: min(height, fullGridHeight),
                            alignment: .top
                        )
                        .frame(width: launcherContentWidth, height: height, alignment: .center)
                        .offset(y: height > 700 ? -8 : 0)
                        // Animate reorder previews so the icons at the squeezed
                        // slot slide aside instead of jumping. This spring used to
                        // re-layout the whole grid on every mutation (janky), but
                        // reorders are now throttled in the store and a pure
                        // reorder keeps every tile's params equal — `.equatable()`
                        // skips all tile bodies, so this only animates the
                        // position shifts. Drop/folder animations still apply their
                        // own `withAnimation` at the call site.
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.82, blendDuration: 0.12),
                            value: store.entries
                        )
                    }
                }
                .frame(width: pageWidth, height: height, alignment: .center)
            }
        }
        .offset(x: -CGFloat(store.currentPage) * pageWidth)
        .animation(reduceMotion ? nil : .snappy(duration: 0.28), value: store.currentPage)
        .frame(width: pageWidth, height: height, alignment: .leading)
        .clipped()
    }
}

struct ContentView: View {
    /// Full-screen window (== the display frame). The content spans this.
    let screenSize: CGSize
    /// Rect inside the window where the launcher content lives — the display
    /// area above/outside the Dock. The grid/search never enter the Dock zone.
    let contentRect: CGRect
    let searchTopObstruction: CGFloat
    let screenSafeInsets: EdgeInsets
    @EnvironmentObject private var store: LauncherStore
    @EnvironmentObject private var controller: LauncherController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Finger-follow offset during a page swipe. `@GestureState` resets to zero
    /// automatically when the drag ends, in the same transaction as the
    /// `currentPage` change, so the release animation (driven by the wrapper's
    /// `.animation(value: store.currentPage)`) rides one continuous curve.
    /// Stored here — not in `store` — so a swipe never invalidates the tiles.
    @GestureState private var pageDragOffset: CGFloat = 0
    @AppStorage("grid-columns") private var columnCount = 7
    @AppStorage("grid-rows") private var rowCount = 5
    @AppStorage("icon-size") private var iconSize = 104.0

    private var pageSize: Int { max(1, store.pageCapacity) }
    private var contentSize: CGSize { contentRect.size }
    private var horizontalScreenMargin: CGFloat {
        min(96, max(60, contentSize.width * 0.047))
    }
    private var bottomScreenMargin: CGFloat { 14 + screenSafeInsets.bottom }
    private var launcherContentWidth: CGFloat {
        max(
            320,
            contentSize.width
                - horizontalScreenMargin * 2
                - screenSafeInsets.leading
                - screenSafeInsets.trailing
        )
    }
    private var launcherContentHeight: CGFloat {
        max(320, contentSize.height - screenSafeInsets.top - bottomScreenMargin)
    }

    /// The right-click menu for blank space (formerly the backdrop's
    /// `.contextMenu`), now hosted by `BlankAreaCatcher`.
    private var backdropMenuItems: [ContextMenuItem] {
        [
            ContextMenuItem(title: "排序方式", submenu: [
                ContextMenuItem(title: "自定义排序") { store.sortMode = .custom },
                ContextMenuItem(title: "名称排序") { store.sortMode = .name },
                ContextMenuItem(title: "安装时间排序") { store.sortMode = .installDate },
                ContextMenuItem(title: "使用频率排序") { store.sortMode = .frequency }
            ]),
            ContextMenuItem(title: "重新扫描应用") { store.scanApplications() },
            ContextMenuItem(title: nil),
            ContextMenuItem(title: "退出 LunchPad") { NSApp.terminate(nil) }
        ]
    }

    var body: some View {
        ZStack {
            // The wallpaper is no longer drawn here: the launcher panel hosts
            // it on a separate static full-screen layer behind this content
            // layer (see LauncherRootView), so the launcher GRID can zoom
            // around the screen centre while the blurred wallpaper stays
            // perfectly still and full-bleed — no edge gaps, no menu-bar seam.
            // The search field above counter-scales itself (see SearchField) so
            // it stays as native chrome and never gets clipped.
            // Any click on blank space dismisses on the FIRST click — an
            // NSView-backed surface, because SwiftUI's `.onTapGesture` would
            // swallow the first click while the search field is focused. It sits
            // above the backdrop but below the content, so it only receives the
            // clicks no interactive view above it claims. Right-clicking it
            // shows the backdrop's sort/scan/quit menu.
            BlankAreaCatcher(
                onDismiss: { controller.hide() },
                menuItems: backdropMenuItems
            )
                .frame(width: screenSize.width, height: screenSize.height)

            VStack(spacing: 0) {
                HStack {
                    // The real search capsule lives in its own window above the
                    // menu bar (LauncherSearchPanel); its rest position is
                    // computed in LauncherController from the same geometry used
                    // here. Keep an identical 250×42 transparent placeholder so
                    // the grid below keeps its vertical position.
                    Color.clear
                        .frame(width: 250, height: 42)
                }
                .padding(.horizontal, 20)
                .offset(y: searchTopObstruction > 0 ? searchTopObstruction + 2 : 24)

                Group {
                    if store.isScanning && store.entries.isEmpty {
                        ProgressView("正在整理应用…")
                            .controlSize(.large)
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ZStack {
                            // The full grid stays in the hierarchy — hidden
                            // while searching — so deleting the last search
                            // character doesn't rebuild every tile in one frame
                            // (a narrow query leaves most of the page to be
                            // recreated); it simply reappears. The search grid
                            // overlays it on top.
                            pagedGrid(entries: store.gridEntries)
                                .opacity(store.searchText.isEmpty ? 1 : 0)
                                .allowsHitTesting(store.searchText.isEmpty)
                            if !store.searchText.isEmpty {
                                if store.visibleEntries.isEmpty {
                                    // No matches — the paged grid would be blank.
                                    searchResults
                                } else {
                                    pagedGrid(entries: store.visibleEntries)
                                }
                            }
                        }
                    }
                }
                .padding(.top, 32 + (searchTopObstruction > 0 ? 22 : 0))

                if !store.visibleEntries.isEmpty {
                    pageIndicator
                        .padding(.top, 8)
                }
            }
            // Keep the launcher inside an explicit per-screen content rectangle.
            // Padding changes a SwiftUI view's ideal size and caused the wider
            // external-display grid to be clipped on the built-in display.
            .frame(width: launcherContentWidth, height: launcherContentHeight)
            .offset(
                x: (screenSafeInsets.leading - screenSafeInsets.trailing) / 2,
                y: (screenSafeInsets.top - bottomScreenMargin) / 2
            )
            // The window is full-screen but the content sits only in the
            // Dock-excluded rect. `contentRect.midY` is in AppKit (bottom-up)
            // coordinates; SwiftUI's position is top-down.
            .frame(width: contentSize.width, height: contentSize.height)
            .position(
                x: contentRect.midX,
                y: screenSize.height - contentRect.midY
            )
            .opacity(store.openFolderID == nil ? 1 : 0)
            .scaleEffect(store.openFolderID == nil ? 1 : 0.96)
            .blur(radius: store.openFolderID == nil ? 0 : 8)
            .animation(.spring(response: 0.36, dampingFraction: 0.86), value: store.openFolderID)

            if let folderID = store.openFolderID, let folder = store.folder(id: folderID) {
                FolderOverlay(folder: folder)
                    .transition(.scale(scale: 0.94, anchor: .center).combined(with: .opacity))
                    // 全屏：遮罩与拖放事件区域必须覆盖到屏幕底（含 Dock 区域），
                    // 否则拖到框下方的 Dock 条时收不到事件、文件夹无法关闭。
                    .frame(width: screenSize.width, height: screenSize.height)
                    .position(
                        x: screenSize.width / 2,
                        y: screenSize.height / 2
                    )
            }

        }
        .frame(width: screenSize.width, height: screenSize.height)
        // Backdrop + content opacity/scale are driven by the panel's layer
        // (via the gesture animator) — no SwiftUI-level opacity/scaleEffect,
        // so a gesture never re-renders this view tree.
        .preferredColorScheme(.dark)
        .alert("LunchPad", isPresented: Binding(
            get: { store.errorMessage != nil },
            set: { if !$0 { store.errorMessage = nil } }
        )) {
            Button("好") { store.errorMessage = nil }
        } message: {
            Text(store.errorMessage ?? "")
        }
        .alert("应用显示名称", isPresented: Binding(
            get: { store.aliasRequest != nil },
            set: { if !$0 { store.aliasRequest = nil } }
        )) {
            TextField("名称", text: $store.aliasDraft)
            Button("取消", role: .cancel) { store.aliasRequest = nil }
            Button("保存") { store.commitAlias() }
        } message: {
            Text("只改变 LunchPad 中显示的名称，不会修改应用本身。")
        }
        .alert("切换到自定义排序？", isPresented: Binding(
            get: { store.reorderToCustomPrompt },
            set: { if !$0 { store.cancelReorderToCustom() } }
        )) {
            Button("取消", role: .cancel) { store.cancelReorderToCustom() }
            Button("切换并调整位置") { store.confirmReorderToCustom() }
        } message: {
            Text("调整位置需要切换到「自定义排序」，之后你手动排好的顺序会一直保留。")
        }
        .onChange(of: store.searchText) { _, _ in store.currentPage = 0 }
        .onChange(of: store.uninstallRequest?.id) { _, _ in
            controller.synchronizeUninstallPresentation()
        }
    }

    private func pagedGrid(entries: [LauncherEntry]) -> some View {
        GeometryReader { proxy in
            // Page transitions use the full display width so icons travel across
            // the whole screen. Grid metrics still use the centered content width.
            let metrics = adaptiveMetrics(for: CGSize(
                width: launcherContentWidth,
                height: proxy.size.height
            ))
            let pages = entries.chunked(into: metrics.pageSize)
            PagesGrid(
                entries: entries,
                metrics: metrics,
                pageWidth: proxy.size.width,
                height: proxy.size.height,
                launcherContentWidth: launcherContentWidth
            )
            // The finger-follow offset lives OUTSIDE the page strip. Its inputs
            // (metrics, sizes) are stable during a swipe, so moving the strip by
            // `pageDragOffset` never re-evaluates the tiles — only this cheap
            // wrapper body runs per mouse move. On release the `@GestureState`
            // resets this offset while `currentPage` changes in the same
            // transaction, so this animation eases it back to zero as the strip
            // slides onto the new page — one continuous motion.
            .offset(x: pageDragOffset)
            .animation(reduceMotion ? nil : .snappy(duration: 0.28), value: store.currentPage)
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .leading)
            .clipped()
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 24)
                    .updating($pageDragOffset) { value, state, _ in
                        let horizontal = value.translation.width
                        let atFirst = store.currentPage == 0 && horizontal > 0
                        let atLast = store.currentPage == max(0, pages.count - 1) && horizontal < 0
                        state = (atFirst || atLast) ? horizontal * 0.2 : horizontal
                    }
                    .onEnded { value in
                        let threshold = proxy.size.width * 0.12
                        let predicted = value.predictedEndTranslation.width
                        if predicted < -threshold {
                            store.currentPage = min(store.currentPage + 1, max(0, pages.count - 1))
                        } else if predicted > threshold {
                            store.currentPage = max(store.currentPage - 1, 0)
                        }
                    }
            )
            .overlay {
                if store.draggedEntryID != nil {
                    HStack {
                        DragPageEdge(direction: -1)
                        Spacer()
                        DragPageEdge(direction: 1)
                    }
                }
            }
            .onAppear {
                store.updateAdaptiveGrid(columns: metrics.columns, rows: metrics.rows)
            }
            .onChange(of: metrics) { _, value in
                store.updateAdaptiveGrid(columns: value.columns, rows: value.rows)
            }
            // Clamp the current page when the visible set shrinks (typing in
            // search filters to fewer pages, or apps were removed) — otherwise
            // the strip would rest past the last page and show blank.
            .onChange(of: store.visibleEntries.count) { _, count in
                let last = max(0, Int(ceil(Double(count) / Double(metrics.pageSize))) - 1)
                if store.currentPage > last { store.currentPage = last }
            }
        }
        .frame(width: screenSize.width)
    }

    /// Shown only when a search has no matches (the paged grid handles results).
    private var searchResults: some View {
        ContentUnavailableView.search(text: store.searchText)
            .foregroundStyle(.white.opacity(0.8))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                BlankAreaCatcher(onDismiss: { controller.hide() })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
    }

    private func adaptiveMetrics(for size: CGSize) -> LauncherGridMetrics {
        let usableWidth = max(280, size.width - 44)
        // 44pt is the compact icon floor. Keep another 28pt for the tile's
        // horizontal breathing room and 14pt between columns.
        let maximumColumns = max(1, Int((usableWidth + 14) / 86))
        let columns = min(max(1, columnCount), maximumColumns)

        // A compact tile needs 100pt (44pt icon + 56pt label/padding), plus
        // the 6pt inter-row spacing. Never force more rows than actually fit.
        let usableHeight = max(100, size.height)
        let maximumRows = max(1, Int((usableHeight + 6) / 106))
        let rows = min(max(1, rowCount), maximumRows)

        let cellWidth = (usableWidth - CGFloat(max(0, columns - 1)) * 14) / CGFloat(columns)
        let rowHeight = (usableHeight - CGFloat(max(0, rows - 1)) * 6) / CGFloat(rows)
        // A tile consumes icon + 8pt spacing + 32pt label + 12pt vertical padding.
        // Keep an extra 4pt reserve so LazyVGrid never overlaps rows on compact displays.
        let fittedIcon = min(cellWidth - 28, rowHeight - 56)
        let effectiveIcon = min(CGFloat(iconSize), max(44, fittedIcon))
        return LauncherGridMetrics(
            columns: columns,
            rows: rows,
            iconSize: effectiveIcon,
            cellWidth: cellWidth
        )
    }

    private var pageIndicator: some View {
        let count = max(1, Int(ceil(Double(store.visibleEntries.count) / Double(pageSize))))
        return HStack(spacing: 9) {
            ForEach(0..<count, id: \.self) { page in
                Circle()
                    .fill(page == store.currentPage ? Color.white : Color.white.opacity(0.35))
                    .frame(width: 7, height: 7)
                    .contentShape(Rectangle().inset(by: -5))
                    .onTapGesture { store.currentPage = page }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .glassEffect(.regular, in: Capsule())
    }
}

struct FolderRenameDialog: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @FocusState private var nameIsFocused: Bool
    @State private var name: String
    let onCancel: () -> Void
    let onSave: (String) -> Void

    init(name: String, onCancel: @escaping () -> Void, onSave: @escaping (String) -> Void) {
        _name = State(initialValue: name)
        self.onCancel = onCancel
        self.onSave = onSave
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let card = RoundedRectangle(cornerRadius: 24)
        let field = RoundedRectangle(cornerRadius: 11)

        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 21, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 42, height: 42)
                    .background(
                        Color(red: 0.23, green: 0.46, blue: 0.91).gradient,
                        in: RoundedRectangle(cornerRadius: 12)
                    )
                    .accessibilityHidden(true)
                Text("重命名文件夹")
                    .font(.system(size: 20, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
            }

            TextField("文件夹名称", text: $name)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .focused($nameIsFocused)
                .onSubmit(save)
                .padding(.horizontal, 12)
                .frame(height: 38)
                .background(.black.opacity(0.26), in: field)
                .overlay {
                    field.strokeBorder(
                        nameIsFocused ? Color.blue.opacity(0.85) : Color.white.opacity(0.14),
                        lineWidth: 1
                    )
                    .allowsHitTesting(false)
                }

            HStack(spacing: 10) {
                Spacer()
                Button("取消", action: onCancel)
                    .buttonStyle(.bordered)
                Button("保存", action: save)
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmedName.isEmpty)
            }
            .controlSize(.large)
        }
        .padding(22)
        .frame(width: 376)
        .background {
            if reduceTransparency {
                card.fill(Color(white: 0.15))
            } else {
                card.fill(.regularMaterial)
                    .overlay {
                        card.fill(.linearGradient(
                            colors: [.white.opacity(0.09), .black.opacity(0.14)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ))
                    }
            }
        }
        .overlay { card.strokeBorder(.white.opacity(0.15)).allowsHitTesting(false) }
        .shadow(color: .black.opacity(0.38), radius: 12, y: 6)
        .padding(26)
        .preferredColorScheme(.dark)
        .task { nameIsFocused = true }
    }

    private func save() {
        guard !trimmedName.isEmpty else { return }
        onSave(trimmedName)
    }
}

struct UninstallConfirmationView: View {
    @EnvironmentObject private var store: LauncherStore
    let request: UninstallRequest
    @State private var groups: [UninstallFileGroup] = []
    @State private var selectedFileIDs: Set<String> = []
    @State private var expandedGroupIDs: Set<String> = []
    @State private var isScanning = true
    @State private var isDeleting = false

    private var selectedFiles: [UninstallFileCandidate] {
        groups.flatMap(\.files).filter { selectedFileIDs.contains($0.id) }
    }

    /// Live check: a protected path in the current selection that the app
    /// cannot delete without Full Disk Access (verified: admin `rm` is denied
    /// there too, so warn before the user starts).
    private var showsDiskAccessWarning: Bool {
        guard !isScanning, !LauncherStore.hasFullDiskAccess() else { return false }
        return selectedFiles.contains { LauncherStore.isSystemProtectedPath($0.url) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: request.application.path))
                    .resizable()
                    .scaledToFit()
                .frame(width: 54, height: 54)
                VStack(alignment: .leading, spacing: 4) {
                    Text("卸载“\(request.application.name)”？")
                        .font(.title2.weight(.semibold))
                    Text("应用及勾选的关联文件将被永久删除，此操作无法恢复。")
                        .foregroundStyle(.secondary)
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "appstore")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(request.application.url.lastPathComponent)
                                .fontWeight(.medium)
                            Text((request.application.path as NSString).abbreviatingWithTildeInPath)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)

                    if isScanning {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text("正在查找关联文件和缓存…")
                                .foregroundStyle(.secondary)
                        }
                        .padding(.leading, 24)
                        .padding(.vertical, 12)
                    } else if groups.isEmpty {
                        Text("没有找到可确认归属于此应用的关联文件。")
                            .foregroundStyle(.secondary)
                            .padding(.leading, 24)
                            .padding(.vertical, 10)
                    } else {
                        ForEach(groups) { group in
                            DisclosureGroup(
                                isExpanded: Binding(
                                    get: { expandedGroupIDs.contains(group.id) },
                                    set: { expanded in
                                        if expanded { expandedGroupIDs.insert(group.id) }
                                        else { expandedGroupIDs.remove(group.id) }
                                    }
                                )
                            ) {
                                VStack(alignment: .leading, spacing: 7) {
                                    ForEach(group.files) { file in
                                        Toggle(isOn: Binding(
                                            get: { selectedFileIDs.contains(file.id) },
                                            set: { selected in
                                                if selected { selectedFileIDs.insert(file.id) }
                                                else { selectedFileIDs.remove(file.id) }
                                            }
                                        )) {
                                            HStack(spacing: 8) {
                                                Image(systemName: file.isDirectory ? "folder.fill" : "doc.fill")
                                                    .foregroundStyle(.secondary)
                                                    .frame(width: 18)
                                                VStack(alignment: .leading, spacing: 2) {
                                                    Text(file.url.lastPathComponent)
                                                        .lineLimit(1)
                                                    Text((file.url.path as NSString).abbreviatingWithTildeInPath)
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                        .lineLimit(1)
                                                        .truncationMode(.middle)
                                                }
                                                Spacer(minLength: 8)
                                                Text(file.formattedSize)
                                                    .font(.caption.monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        .toggleStyle(.checkbox)
                                    }
                                }
                                .padding(.leading, 22)
                                .padding(.vertical, 5)
                            } label: {
                                HStack {
                                    Text(group.name).fontWeight(.medium)
                                    Text("\(group.files.count) 项")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text(group.formattedSize)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }
            .frame(height: 330)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))

            if showsDiskAccessWarning {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "lock.shield.fill")
                        .font(.title3)
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("未授予「完全磁盘访问」，勾选的沙盒容器将无法删除")
                            .font(.footnote.weight(.medium))
                        Text("系统设置 → 隐私与安全性 → 完全磁盘访问，开启 LunchPad 后再删除")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button("打开系统设置") {
                        NSWorkspace.shared.open(URL(
                            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
                        )!)
                    }
                    .controlSize(.small)
                }
                .padding(10)
                .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
            }

            HStack {
                Text(isScanning ? "正在计算…" : "将同时处理 \(selectedFiles.count) 个关联项目")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("取消") { store.cancelUninstall() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isDeleting)
                Button("永久删除", role: .destructive) {
                    isDeleting = true
                    store.confirmUninstall(
                        request.application,
                        relatedFiles: selectedFiles.map(\.url)
                    )
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isScanning || isDeleting)
            }
        }
        .padding(22)
        // Fill the full panel frame (700×520) so the material background reaches
        // the edges. The content is naturally ~488pt tall, so without filling,
        // the outer fixed-size frame centers it and leaves transparent strips at
        // the top and bottom that show the dimming layer behind as black bands.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(.white.opacity(0.16), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.42), radius: 30, y: 14)
        .interactiveDismissDisabled(isDeleting)
        .task(id: request.id) {
            let discoveredGroups = await UninstallFileScanner.scan(for: request.application)
            guard !Task.isCancelled else { return }
            groups = discoveredGroups
            selectedFileIDs = Set(discoveredGroups.flatMap(\.files).map(\.id))
            expandedGroupIDs = Set(discoveredGroups.map(\.id))
            isScanning = false
        }
    }
}

struct LauncherBackdrop: View {
    let systemWallpaperURL: () -> URL?
    let screenSize: CGSize
    @EnvironmentObject private var backgroundImage: LauncherBackgroundImage
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage("background-blur-radius") private var blurRadius = 34.0

    var body: some View {
        ZStack {
            // Keep a fully opaque base under every backdrop variant. In
            // particular, never sample the windows behind the launcher.
            Color.black
            if let wallpaper = wallpaperImage {
                Image(nsImage: wallpaper)
                    .resizable()
                    .scaledToFill()
                    .frame(width: screenSize.width, height: screenSize.height)
                    .clipped()
            } else {
                Color(nsColor: .windowBackgroundColor)
            }
            if !reduceTransparency {
                LinearGradient(
                    colors: [.black.opacity(0.12), .black.opacity(0.30)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                RadialGradient(
                    colors: [.white.opacity(0.10), .clear],
                    center: .top,
                    startRadius: 20,
                    endRadius: 760
                )
            }
        }
        .ignoresSafeArea()
    }

    /// The wallpaper is pre-blurred and cached (keyed by blur radius), so the
    /// backdrop never runs a live `.blur()` filter while panels are scaling.
    private var wallpaperImage: NSImage? {
        let cache = LauncherWallpaperCache.shared
        if let custom = cache.image(for: backgroundImage.url, screenSize: screenSize, blurRadius: blurRadius) {
            return custom
        }
        guard !reduceTransparency else { return nil }
        return cache.image(
            for: systemWallpaperURL(),
            screenSize: screenSize,
            blurRadius: blurRadius
        )
    }
}

/// The static, full-screen wallpaper surface of the launcher. Hosted on its
/// own NSHostingView BEHIND the zooming content layer (see LauncherRootView),
/// so the blurred wallpaper stays still and full-bleed while the grid and
/// search field zoom in/out around the screen centre.
struct LauncherWallpaperRoot: View {
    let systemWallpaperURL: () -> URL?
    let screenSize: CGSize

    var body: some View {
        LauncherBackdrop(systemWallpaperURL: systemWallpaperURL, screenSize: screenSize)
        .frame(width: screenSize.width, height: screenSize.height)
        .preferredColorScheme(.dark)
    }
}

/// Pixel-aligned crop of the full-screen launcher backdrop for the small panel
/// that covers the system menu bar. Shifting the same full-size backdrop down
/// aligns its top edge with the display before this view clips the remainder.
struct LauncherMenuBarCoverView: View {
    let systemWallpaperURL: () -> URL?
    let screenSize: CGSize
    let coverHeight: CGFloat

    @EnvironmentObject private var controller: LauncherController

    var body: some View {
        ZStack {
            LauncherBackdrop(systemWallpaperURL: systemWallpaperURL, screenSize: screenSize)
            .frame(width: screenSize.width, height: screenSize.height)
            .offset(y: max(0, screenSize.height - coverHeight) / 2)

            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { controller.hide() }
        }
        .frame(width: screenSize.width, height: coverHeight)
        .clipped()
        .preferredColorScheme(.dark)
    }
}

/// Right-click menu item model for `BlankAreaCatcher`. A `nil` title with no
/// action or submenu renders as a separator.
private struct ContextMenuItem {
    var title: String?
    var keyEquivalent: String = ""
    var submenu: [ContextMenuItem]?
    var action: (() -> Void)?
}

/// Retains an `NSMenuItem` action closure. `NSMenuItem.target` is weak, so the
/// owning menu must keep its targets alive — see
/// `BlankAreaCatcherView.menuTargets`.
private final class MenuActionTarget: NSObject {
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func perform(_ sender: Any?) { action() }
}

/// Full-screen blank-space hit target for the launcher window.
///
/// SwiftUI's `.onTapGesture` swallows the first click while a text field is
/// focused — the click is consumed re-affirming focus — so clicking blank space
/// next to the search field only dismissed the launcher on the second click. A
/// plain NSView's `mouseDown` fires on the first click regardless of the
/// window's first responder, so the launcher's blank surfaces are backed by
/// this view: any click that reaches it dismisses immediately.
private struct BlankAreaCatcher: NSViewRepresentable {
    var onDismiss: () -> Void
    var menuItems: [ContextMenuItem] = []

    func makeNSView(context: Context) -> BlankAreaCatcherView {
        let view = BlankAreaCatcherView()
        view.onDismiss = onDismiss
        view.contextMenuModel = menuItems
        return view
    }

    func updateNSView(_ view: BlankAreaCatcherView, context: Context) {
        view.onDismiss = onDismiss
        view.contextMenuModel = menuItems
    }

    final class BlankAreaCatcherView: NSView {
        var onDismiss: (() -> Void)?
        var contextMenuModel: [ContextMenuItem] = [] {
            didSet { rebuildMenu() }
        }
        /// `NSMenuItem.target` is weak, so the menu's action objects must be
        /// retained here for as long as the menu is installed.
        private var menuTargets: [NSObject] = []

        override func mouseDown(with event: NSEvent) {
            onDismiss?()
        }

        private func rebuildMenu() {
            menuTargets.removeAll()
            let menu = NSMenu()
            fill(menu, with: contextMenuModel)
            self.menu = menu
        }

        private func fill(_ menu: NSMenu, with items: [ContextMenuItem]) {
            for item in items {
                if let submenu = item.submenu {
                    let sub = NSMenu()
                    fill(sub, with: submenu)
                    let menuItem = NSMenuItem(title: item.title ?? "", action: nil, keyEquivalent: "")
                    menuItem.submenu = sub
                    menu.addItem(menuItem)
                } else if let action = item.action {
                    let target = MenuActionTarget(action)
                    menuTargets.append(target)
                    let menuItem = NSMenuItem(
                        title: item.title ?? "",
                        action: #selector(MenuActionTarget.perform(_:)),
                        keyEquivalent: item.keyEquivalent
                    )
                    menuItem.target = target
                    menu.addItem(menuItem)
                } else {
                    menu.addItem(.separator())
                }
            }
        }
    }
}

/// The search capsule. It lives in its OWN full-screen window at a level
/// above the menu bar (see `LauncherSearchPanel`), so it can zoom together
/// with the launcher grid without ever being clipped by the menu-bar strip.
private struct SearchField: View {
    @Binding var text: String
    let isFocused: FocusState<Bool>.Binding
    let onSubmit: () -> Void
    let onSettings: () -> Void

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.white.opacity(0.72))
            TextField("搜索应用", text: $text)
                .textFieldStyle(.plain)
                .focused(isFocused)
                .font(.system(size: 16, weight: .medium))
                .onSubmit(onSubmit)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.white.opacity(0.62))
                }
                .buttonStyle(.plain)
            } else {
                Menu {
                    Button("设置…", action: onSettings)
                    Divider()
                    Button("退出 LunchPad") { NSApp.terminate(nil) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.white.opacity(0.72))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("更多")
            }
        }
        .padding(.horizontal, 15)
        .frame(height: 42)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// The full-screen root hosted inside `LauncherSearchPanel` (a window at a
/// level ABOVE the menu bar). It draws the search capsule at the slot reported
/// by the main content window; because the whole hosting layer is scaled each
/// frame by the animator exactly like the grid layer, the capsule zooms
/// together with the grid and — being above the menu bar — is never clipped by
/// the menu-bar strip.
struct LauncherSearchFieldHost: View {
    @EnvironmentObject private var store: LauncherStore
    @EnvironmentObject private var controller: LauncherController
    @FocusState private var focused: Bool

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                // `searchBarSlot` is computed in LauncherController from the same
                // geometry that positions the main content, so the capsule sits
                // exactly where the grid's transparent placeholder reserves.
                let slot = controller.searchBarSlot
                if slot != .zero {
                    SearchField(
                        text: $store.searchText,
                        isFocused: $focused,
                        onSubmit: {
                            if let application = store.filteredApplications.first {
                                controller.launch(application)
                            }
                        },
                        onSettings: controller.showSettings
                    )
                    .frame(width: slot.width, height: slot.height)
                    .position(x: slot.midX, y: slot.midY)
                    .opacity(store.openFolderID == nil ? 1 : 0)
                    .allowsHitTesting(store.openFolderID == nil)
                    .animation(.spring(response: 0.3, dampingFraction: 0.85), value: store.openFolderID)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .preferredColorScheme(.dark)
        .onAppear { focused = true }
        .onChange(of: store.openFolderID) { _, id in
            if id == nil, controller.isPresented { focused = true }
        }
        .onChange(of: controller.isPresented) { _, presented in
            guard presented else { return }
            // `.onAppear` fires only when the view is first mounted, so a
            // re-invoked launcher wouldn't re-focus the field. `show()` flips
            // `isPresented` before the search panel is made key, so defer
            // focus to the next main-loop tick.
            Task { @MainActor in focused = true }
        }
    }
}

/// Sort-mode picker shown next to the search field. The icon mirrors the active
/// mode so the current ordering is visible at a glance.
/// A single icon tile. Pure data: everything it renders — the entry, the
/// per-tile drag/selection flags, and the store/controller references — arrives
/// as a parameter from the parent grid, which is the only view observing
/// `store`. Combined with `.equatable()` at the call site, a store change
/// (drag target, folder candidate, reorder) re-evaluates only the one or two
/// tiles whose flags actually changed, instead of all ~120 page tiles.
private struct LauncherTile: View, Equatable {
    let entry: LauncherEntry
    let iconSize: CGFloat
    let tileWidth: CGFloat
    let store: LauncherStore
    let controller: LauncherController
    let isDragged: Bool
    let isDragTarget: Bool
    let isFolderCandidate: Bool
    let isSelected: Bool
    let optionIsPressed: Bool
    let dragHoverProgress: CGFloat

    static func == (lhs: LauncherTile, rhs: LauncherTile) -> Bool {
        lhs.entry == rhs.entry
            && lhs.iconSize == rhs.iconSize
            && lhs.tileWidth == rhs.tileWidth
            && lhs.store === rhs.store
            && lhs.controller === rhs.controller
            && lhs.isDragged == rhs.isDragged
            && lhs.isDragTarget == rhs.isDragTarget
            && lhs.isFolderCandidate == rhs.isFolderCandidate
            && lhs.isSelected == rhs.isSelected
            && lhs.optionIsPressed == rhs.optionIsPressed
            && lhs.dragHoverProgress == rhs.dragHoverProgress
    }

    private var iconScale: CGFloat {
        isFolderCandidate ? 1.11 : (isDragTarget ? 1.035 : 1)
    }

    var body: some View {
        VStack(spacing: 8) {
            ZStack(alignment: .topLeading) {
                icon
                    .frame(width: iconSize, height: iconSize)
                    .background {
                        GeometryReader { iconGeometry in
                            Color.clear
                                .onAppear {
                                    store.updateRootApplicationRect(
                                        entryID: entry.id,
                                        frame: iconGeometry.frame(in: .global)
                                    )
                                }
                                .onChange(of: iconGeometry.frame(in: .global)) { _, frame in
                                    store.updateRootApplicationRect(entryID: entry.id, frame: frame)
                                }
                                .onDisappear { store.removeRootApplicationRect(entryID: entry.id) }
                        }
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .onTapGesture(perform: activate)
                    .scaleEffect(iconScale)
                    .background {
                        if isSelected {
                            GlassSelectionHighlight(size: iconSize + 14)
                                .transition(.scale(scale: 0.90).combined(with: .opacity))
                        }
                    }
                    .background {
                        if isDragTarget {
                            RoundedRectangle(cornerRadius: iconSize * 0.27, style: .continuous)
                                .fill(.white.opacity(isFolderCandidate ? 0.13 : 0.06))
                                .padding(-10)
                                .scaleEffect(isFolderCandidate ? 1.04 : 0.94)
                        }
                    }
                    .overlay {
                        if isFolderCandidate {
                            RoundedRectangle(cornerRadius: iconSize * 0.24, style: .continuous)
                                .stroke(.white.opacity(0.72), lineWidth: 1.5)
                                .padding(-8)
                        }
                    }
                    .animation(.spring(response: 0.34, dampingFraction: 0.68), value: isDragTarget)
                    .animation(.spring(response: 0.30, dampingFraction: 0.62), value: isFolderCandidate)
                    .animation(.spring(response: 0.26, dampingFraction: 0.78), value: isSelected)

                if optionIsPressed, let application = store.application(in: entry), !application.isProtected {
                    Button { store.requestUninstall(application) } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 22, weight: .semibold))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .gray.opacity(0.95))
                            .shadow(radius: 3)
                    }
                    .buttonStyle(.plain)
                    .offset(x: -8, y: -7)
                }
            }
            .modifier(NativeJiggleModifier(
                active: optionIsPressed,
                phase: Double(abs(entry.id.hashValue % 997)) / 997.0 * .pi * 2
            ))

            Text(store.title(for: entry))
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(height: 32, alignment: .top)
                .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .scaleEffect(isDragged ? 0.88 : 1)
        // The placeholder fade is also the spring-load clock. When it reaches
        // zero, the store consumes this slot and opens the hovered folder in
        // the animation completion callback.
        .opacity(isDragged ? 0.24 * (1 - dragHoverProgress) : 1)
        .animation(.spring(response: 0.30, dampingFraction: 0.74), value: isDragged)
        .zIndex(isDragTarget ? 2 : (isDragged ? 1 : 0))
        .transition(.scale(scale: 0.78).combined(with: .opacity))
        .onDrag {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.74)) {
                store.beginDrag(entry)
            }
            if let application = store.application(in: entry) {
                DragIconWindowController.shared.begin(path: application.path, size: iconSize)
                return NSItemProvider(object: application.url as NSURL)
            }
            return NSItemProvider(object: entry.id as NSString)
        } preview: {
            nativeDragPreview
        }
        .onDrop(
            of: [UTType.fileURL, UTType.utf8PlainText],
            delegate: EntryDropDelegate(target: entry, tileWidth: tileWidth, store: store)
        )
        .contextMenu {
            switch entry {
            case .application(let application):
                Button("打开") { controller.launch(application) }
                Button("重命名…") { store.requestAlias(for: application) }
                Button("在访达中显示") { store.revealInFinder(application) }
                Button("从 LunchPad 隐藏") { store.hide(application) }
                Divider()
                if !application.isProtected {
                    Button("卸载应用", role: .destructive) { store.requestUninstall(application) }
                }
            case .folder(let folder):
                Button("打开文件夹") { store.openFolder(folder) }
                Button("重命名…") { controller.presentFolderRenameDialog(id: folder.id) }
            }
        }
    }

    @ViewBuilder
    private var icon: some View {
        switch entry {
        case .application(let application):
            ApplicationIcon(path: application.path)
        case .folder(let folder):
            FolderIcon(folder: folder, size: iconSize * 0.92)
        }
    }

    @ViewBuilder
    private var dragPreview: some View {
        switch entry {
        case .application(let application):
            HighResolutionApplicationDragPreview(path: application.path, size: iconSize)
        case .folder(let folder):
            FolderIcon(folder: folder, size: iconSize * 0.92)
                .frame(width: iconSize, height: iconSize)
        }
    }

    @ViewBuilder
    private var nativeDragPreview: some View {
        switch entry {
        case .application:
            Color.clear.frame(width: 1, height: 1)
        case .folder:
            dragPreview
        }
    }

    private func activate() {
        switch entry {
        case .application(let application): controller.launch(application)
        case .folder(let folder):
            withAnimation(.snappy(duration: 0.3)) { store.openFolder(folder) }
        }
    }
}

/// An App Store download in flight: dimmed artwork with a pie-style progress
/// slice in the middle and the phase ("下载中"/"安装中") below — the icon
/// itself identifies the app. No interaction a real tile has: no drag, drop,
/// context menu, or activation.
private struct DownloadTile: View {
    let download: AppStoreDownload
    let iconSize: CGFloat
    /// 完成后的揭示动画：透明圆从饼图大小放大到抹掉整块遮罩。
    @State private var revealed = false

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                artwork
                // 统一压暗一整层；进度扇形和完成后的圆都是这层遮罩上的
                // “挖孔”——孔内露出未压暗的原图，孔外与整体遮罩同厚。
                Rectangle()
                    .fill(.black.opacity(0.46))
                    .mask { artwork }
                    .mask {
                        // 挖孔 = 整矩形减去扇形（even-odd）：孔内露出原图。
                        WedgeMask(fraction: download.isFinished ? 1 : (download.fraction ?? 0))
                            .fill(style: FillStyle(eoFill: true))
                            .animation(.linear(duration: 0.2),
                                       value: download.isFinished ? 1.0 : (download.fraction ?? 0))
                    }
                    .mask {
                        RevealMask(progress: revealed ? 1 : 0)
                            .fill(style: FillStyle(eoFill: true))
                    }
                if download.fraction == nil, !download.isFinished, download.phase == .installing {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .controlSize(.small)
                        .tint(.white)
                }
            }
            .frame(width: iconSize, height: iconSize)
            .onChange(of: download.isFinished) { _, finished in
                guard finished else { return }
                // 扇形先用 0.2s 补成整圆（透明圆出现），再从中心放大抹掉遮罩。
                withAnimation(.easeInOut(duration: 0.55).delay(0.2)) { revealed = true }
            }

            // 阶段即标签：网格里不需要再读应用名，图标本身已经说明是哪个应用。
            Text(download.phase.label)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(height: 32, alignment: .top)
                .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }

    private var artwork: some View {
        Group {
            if let image = download.icon {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                // Artwork is fetched asynchronously; a neutral tile keeps the
                // grid stable instead of flashing a wrong icon.
                ZStack {
                    RoundedRectangle(cornerRadius: iconSize * 0.24, style: .continuous)
                        .fill(.white.opacity(0.14))
                    VStack(spacing: iconSize * 0.05) {
                        Image(systemName: "arrow.down")
                            .font(.system(size: iconSize * 0.26, weight: .regular))
                        Text(download.phase.label)
                            .font(.system(size: max(10, iconSize * 0.11), weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.9))
                }
            }
        }
        .frame(width: iconSize, height: iconSize)
        .shadow(color: .black.opacity(0.28), radius: 7, y: 5)
    }
}

/// 遮罩的“可见区域”：整块矩形挖掉 12 点起顺时针的进度扇形。
/// `clockwise: false` 在 SwiftUI 翻转坐标系里正是视觉顺时针（点包含测试验证）。
private struct WedgeMask: Shape {
    /// 扇形直径占图标内切圆的比例；RevealMask 的起始圆与此一致。
    static let pieScale: CGFloat = 0.72
    var fraction: Double

    var animatableData: Double {
        get { fraction }
        set { fraction = newValue }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        let clamped = min(max(fraction, 0), 1)
        guard clamped > 0 else { return path }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        path.move(to: center)
        path.addArc(
            center: center,
            radius: min(rect.width, rect.height) / 2 * WedgeMask.pieScale,
            startAngle: .degrees(-90),
            endAngle: .degrees(-90 + 360 * clamped),
            clockwise: false
        )
        path.closeSubpath()
        return path
    }
}

/// 完成揭示：遮罩上再挖一个圆，半径从进度圆大小放大到覆盖整个图标
/// （对角线的一半），把剩余阴影从中心抹掉。
private struct RevealMask: Shape {
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        guard progress > 0 else { return path }
        let base = min(rect.width, rect.height) / 2 * WedgeMask.pieScale
        let cover = sqrt(rect.width * rect.width + rect.height * rect.height) / 2
        let radius = base + (cover - base) * min(max(progress, 0), 1)
        path.addEllipse(in: CGRect(
            x: rect.midX - radius,
            y: rect.midY - radius,
            width: radius * 2,
            height: radius * 2
        ))
        return path
    }
}

private struct GlassSelectionHighlight: View {
    let size: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.245, style: .continuous)
        shape
            .fill(.white.opacity(0.035))
            .frame(width: size, height: size)
            .glassEffect(.regular, in: shape)
            .overlay {
                shape
                    .stroke(.white.opacity(0.42), lineWidth: 1.15)
            }
            .shadow(color: .black.opacity(0.16), radius: 9, y: 4)
    }
}

private struct NativeJiggleModifier: ViewModifier {
    let active: Bool
    let phase: Double

    func body(content: Content) -> some View {
        TimelineView(.animation(minimumInterval: 1.0 / 120.0, paused: !active)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            let rotation = active
                ? sin(time * 18.5 + phase) * 1.28 + sin(time * 29 + phase * 0.63) * 0.28
                : 0
            let x = active ? sin(time * 20 + phase * 1.31) * 0.92 : 0
            let y = active ? cos(time * 16.5 + phase * 0.81) * 0.62 : 0
            let scale = active ? 1 + sin(time * 14 + phase) * 0.003 : 1
            content
                .rotationEffect(.degrees(rotation), anchor: UnitPoint(x: 0.49, y: 0.54))
                .offset(x: x, y: y)
                .scaleEffect(scale)
        }
    }
}

private struct ApplicationIcon: View {
    let path: String
    var showsShadow = true

    var body: some View {
        Image(nsImage: ApplicationIconCache.shared.image(for: path))
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .shadow(color: .black.opacity(showsShadow ? 0.28 : 0), radius: showsShadow ? 7 : 0, y: showsShadow ? 5 : 0)
    }
}

private struct HighResolutionApplicationDragPreview: View {
    let image: NSImage
    let size: CGFloat

    init(path: String, size: CGFloat) {
        self.size = size
        self.image = Self.renderIcon(path: path, pointSize: size)
    }

    var body: some View {
        Image(nsImage: image)
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: size, height: size)
    }

    private static func renderIcon(path: String, pointSize: CGFloat) -> NSImage {
        let source = NSWorkspace.shared.icon(forFile: path)
        let scale = max(3, NSScreen.screens.map(\.backingScaleFactor).max() ?? 2)
        let pixels = max(1, Int(ceil(pointSize * scale)))
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixels,
            pixelsHigh: pixels,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return source }
        bitmap.size = NSSize(width: pointSize, height: pointSize)
        NSGraphicsContext.saveGraphicsState()
        if let context = NSGraphicsContext(bitmapImageRep: bitmap) {
            NSGraphicsContext.current = context
            context.imageInterpolation = .high
            source.draw(
                in: NSRect(x: 0, y: 0, width: pointSize, height: pointSize),
                from: .zero,
                operation: .sourceOver,
                fraction: 1
            )
            context.flushGraphics()
        }
        NSGraphicsContext.restoreGraphicsState()
        let rendered = NSImage(size: bitmap.size)
        rendered.addRepresentation(bitmap)
        return rendered
    }
}

private struct FolderIcon: View {
    let folder: LauncherFolder
    let size: CGFloat
    @State private var isReceivingApplication = false

    var body: some View {
        let spacing = max(1.5, size * 0.03)
        let padding = size * 0.085
        let miniatureSize = (size - padding * 2 - spacing * 2) / 3
        LazyVGrid(
            columns: Array(repeating: GridItem(.fixed(miniatureSize), spacing: spacing), count: 3),
            spacing: spacing
        ) {
            ForEach(folder.applications.prefix(9)) { application in
                ApplicationIcon(path: application.path, showsShadow: false)
                    .frame(width: miniatureSize, height: miniatureSize)
            }
        }
        .padding(padding)
        .frame(width: size, height: size)
        .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                .stroke(.white.opacity(0.16), lineWidth: 1)
        }
        .scaleEffect(isReceivingApplication ? 1.08 : 1)
        .compositingGroup()
        .onChange(of: folder.applications.count) { oldCount, newCount in
            guard newCount > oldCount else { return }
            withAnimation(.spring(response: 0.20, dampingFraction: 0.56)) {
                isReceivingApplication = true
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.13) {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.64)) {
                    isReceivingApplication = false
                }
            }
        }
    }
}

private struct FolderOverlay: View {
    @EnvironmentObject private var store: LauncherStore
    @EnvironmentObject private var controller: LauncherController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let folder: LauncherFolder
    @FocusState private var titleIsFocused: Bool
    /// A spring-loaded folder is inserted while AppKit owns a dragging run loop.
    /// Waiting for `onAppear` to flip this from false can leave the root hidden
    /// and the overlay transparent until the pointer moves again. The parent
    /// transition already supplies the opening animation, so the first frame
    /// must be renderable immediately.
    @State private var appeared = true

    var body: some View {
        // Do not keep rendering the value captured when the overlay opened.
        // Folder reorders mutate the folder inside `store.entries`; resolving
        // it here makes every drag callback and grid pass use that live order.
        let liveFolder = store.folder(id: folder.id) ?? folder
        GeometryReader { proxy in
            let layout = FolderGridLayout(containerWidth: proxy.size.width)
            let folderIconSize = min(110, max(58, layout.cellWidth * 0.62))
            let rowCount = max(1, Int(ceil(Double(liveFolder.applications.count) / Double(layout.columns))))
            let requiredHeight = CGFloat(rowCount) * (folderIconSize + 40)
                + CGFloat(max(0, rowCount - 1)) * 24 + 64
            let panelHeight = min(max(190, requiredHeight), proxy.size.height * 0.56)

            ZStack {
                // First-click dismiss of the folder, same rationale as the
                // root backdrop's `BlankAreaCatcher`.
                BlankAreaCatcher(onDismiss: { closeFolder() })
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    // 拖拽中：浮层空白区域吞掉落点，避免穿透到根网格磁贴；
                    // 进入/移动时按面板位置决定保持或自动关闭。
                    .onDrop(of: [UTType.fileURL, UTType.utf8PlainText], delegate: FolderBlankDropDelegate(store: store))

                VStack(spacing: 30) {
                    Group {
                        if controller.renamingFolderID == folder.id {
                            TextField("文件夹名称", text: $controller.folderNameDraft)
                                .textFieldStyle(.plain)
                                .multilineTextAlignment(.center)
                                .focused($titleIsFocused)
                                .task(id: folder.id) {
                                    titleIsFocused = controller.focusFolderTitleEditor(id: folder.id)
                                }
                                .onSubmit { controller.finishFolderRename() }
                        } else {
                            Button {
                                controller.beginFolderRename(id: folder.id)
                            } label: {
                                Text(liveFolder.name)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("点击重命名文件夹")
                        }
                    }
                    .font(.system(size: min(26, max(19, proxy.size.width * 0.013)), weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .frame(width: min(420, layout.panelWidth * 0.42), height: 42)

                    ScrollViewReader { scroll in
                        ScrollView(.vertical, showsIndicators: false) {
                            LazyVGrid(
                                columns: Array(
                                    repeating: GridItem(.flexible(minimum: 58), spacing: layout.horizontalSpacing),
                                    count: layout.columns
                                ),
                                spacing: 24
                            ) {
                                ForEach(liveFolder.applications) { application in
                                    FolderApplicationTile(
                                        application: application,
                                        folderID: folder.id,
                                        iconSize: folderIconSize,
                                        tileWidth: layout.cellWidth,
                                        store: store,
                                        controller: controller,
                                        optionIsPressed: store.optionIsPressed,
                                        isSelected: store.selectedFolderApplicationID == application.id,
                                        isDragged: store.draggedEntryID == application.id
                                            && store.draggedSourceFolderID == folder.id,
                                        isFolderDropTarget: store.draggedEntryID != nil
                                            && store.draggedEntryID != application.id
                                            && store.dragTargetID == application.id
                                    )
                                    .equatable()
                                    .id(application.id)
                                }
                            }
                            // Keep repeated drag reorders short and non-bouncy.
                            .animation(
                                reduceMotion
                                    ? nil
                                    : (store.draggedEntryID == nil
                                        ? .spring(response: 0.36, dampingFraction: 0.82, blendDuration: 0.12)
                                        : .easeOut(duration: 0.12)),
                                value: liveFolder.applications.map(\.id)
                            )
                            .padding(.horizontal, layout.horizontalPadding)
                            .padding(.vertical, 32)
                        }
                        .onChange(of: store.selectedFolderApplicationID) { _, selectedID in
                            if let selectedID { scroll.scrollTo(selectedID) }
                        }
                    }
                    // Once an icon drag has begun the scroll view must not
                    // compete for the same pointer stream. It otherwise wins
                    // intermittently and folder DropDelegates stop updating.
                    .scrollDisabled(store.draggedEntryID != nil)
                    .frame(width: layout.panelWidth, height: panelHeight)
                    .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 38, style: .continuous))
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 38, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 38, style: .continuous)
                            .stroke(.white.opacity(0.13), lineWidth: 1)
                    }
                    .shadow(color: .black.opacity(0.20), radius: 42, y: 22)
                    // “框”的几何（标题下方的网格面板）上报给 store：
                    // 拖出这个框就算离开文件夹（标题与间隙都算框外）。
                    .background {
                        GeometryReader { boxGeo in
                            Color.clear
                                .onAppear {
                                    store.updateFolderPanelRect(boxGeo.frame(in: .global))
                                }
                                .onChange(of: boxGeo.frame(in: .global)) { _, frame in
                                    store.updateFolderPanelRect(frame)
                                }
                        }
                    }
                }
                .scaleEffect(appeared ? 1 : 0.94)
                .offset(y: appeared ? -16 : 8)
                .opacity(appeared ? 1 : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            withAnimation(reduceMotion ? nil : .spring(response: 0.46, dampingFraction: 0.84)) {
                appeared = true
                store.folderOverlayIsDimmed = true
            }
        }
        .onChange(of: titleIsFocused) { _, focused in
            if !focused, controller.renamingFolderID == folder.id { controller.finishFolderRename() }
        }
        .onDisappear {
            if controller.renamingFolderID == folder.id { controller.finishFolderRename() }
            store.folderOverlayIsDimmed = false
            store.folderPanelRect = nil
            store.clearFolderApplicationRects(folderID: folder.id)
        }
    }

    private func closeFolder() {
        if controller.renamingFolderID == folder.id { controller.finishFolderRename() }
        withAnimation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.92)) {
            appeared = false
            store.folderOverlayIsDimmed = false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (reduceMotion ? 0 : 0.18)) {
            if store.openFolderID == folder.id { store.openFolderID = nil }
        }
    }
}

private struct FolderApplicationTile: View, Equatable {
    let application: LauncherApplication
    let folderID: UUID
    let iconSize: CGFloat
    let tileWidth: CGFloat
    let store: LauncherStore
    let controller: LauncherController
    let optionIsPressed: Bool
    let isSelected: Bool
    let isDragged: Bool
    let isFolderDropTarget: Bool

    static func == (lhs: FolderApplicationTile, rhs: FolderApplicationTile) -> Bool {
        lhs.application == rhs.application
            && lhs.folderID == rhs.folderID
            && lhs.iconSize == rhs.iconSize
            && lhs.tileWidth == rhs.tileWidth
            && lhs.store === rhs.store
            && lhs.controller === rhs.controller
            && lhs.optionIsPressed == rhs.optionIsPressed
            && lhs.isSelected == rhs.isSelected
            && lhs.isDragged == rhs.isDragged
            && lhs.isFolderDropTarget == rhs.isFolderDropTarget
    }

    var body: some View {
        VStack(spacing: 8) {
            ZStack(alignment: .topLeading) {
                ApplicationIcon(path: application.path)
                    .frame(width: iconSize, height: iconSize)
                    .background {
                        GeometryReader { iconGeometry in
                            Color.clear
                                .onAppear {
                                    store.updateFolderApplicationRect(
                                        applicationID: application.id,
                                        folderID: folderID,
                                        frame: iconGeometry.frame(in: .global)
                                    )
                                }
                                .onChange(of: iconGeometry.frame(in: .global)) { _, frame in
                                    store.updateFolderApplicationRect(
                                        applicationID: application.id,
                                        folderID: folderID,
                                        frame: frame
                                    )
                                }
                                .onDisappear {
                                    store.removeFolderApplicationRect(applicationID: application.id, folderID: folderID)
                                }
                        }
                    }
                    .contentShape(RoundedRectangle(cornerRadius: iconSize * 0.22, style: .continuous))
                    .onTapGesture { controller.launch(application) }
                    .background {
                        if isSelected {
                            GlassSelectionHighlight(size: iconSize + 14)
                                .allowsHitTesting(false)
                        }
                    }
                if optionIsPressed, !application.isProtected {
                    Button { store.requestUninstall(application) } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: max(18, iconSize * 0.22), weight: .semibold))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .gray.opacity(0.95))
                    }
                    .buttonStyle(.plain)
                    .offset(x: -7, y: -6)
                }
            }
            .modifier(NativeJiggleModifier(
                active: optionIsPressed,
                phase: Double(abs(application.id.hashValue % 997)) / 997.0 * .pi * 2
            ))

            Text(store.displayName(for: application))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(1)
                .shadow(color: .black.opacity(0.7), radius: 2, y: 1)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .background {
            GeometryReader { tileGeometry in
                Color.clear
                    .onAppear {
                        store.updateFolderApplicationHitRect(
                            applicationID: application.id,
                            folderID: folderID,
                            frame: tileGeometry.frame(in: .global)
                        )
                    }
                    .onChange(of: tileGeometry.frame(in: .global)) { _, frame in
                        store.updateFolderApplicationHitRect(
                            applicationID: application.id,
                            folderID: folderID,
                            frame: frame
                        )
                    }
                    .onDisappear {
                        store.removeFolderApplicationHitRect(
                            applicationID: application.id,
                            folderID: folderID
                        )
                    }
            }
        }
        .scaleEffect(isDragged ? 0.88 : (isFolderDropTarget ? 1.06 : 1))
        .opacity(isDragged ? 0.24 : 1)
        .animation(.spring(response: 0.30, dampingFraction: 0.74), value: isDragged)
        .animation(.spring(response: 0.30, dampingFraction: 0.74), value: isFolderDropTarget)
        .onDrag {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.74)) {
                store.beginFolderDrag(application, folderID: folderID)
            }
            DragIconWindowController.shared.begin(path: application.path, size: iconSize)
            return NSItemProvider(object: application.url as NSURL)
        } preview: {
            Color.clear.frame(width: 1, height: 1)
        }
        .onDrop(
            of: [UTType.fileURL, UTType.utf8PlainText],
            delegate: FolderEntryDropDelegate(
                application: application,
                folderID: folderID,
                tileWidth: tileWidth,
                store: store
            )
        )
        .contextMenu {
            Button("打开") { controller.launch(application) }
            Button("重命名…") { store.requestAlias(for: application) }
            Button("移出文件夹") { store.removeFromFolder(application, folderID: folderID) }
            Button("在访达中显示") { store.revealInFinder(application) }
            if !application.isProtected {
                Divider()
                Button("卸载应用", role: .destructive) { store.requestUninstall(application) }
            }
        }
    }
}

/// 文件夹浮层空白区域的拖放委托：只吞掉落点防止穿透根网格；
/// 文件夹是否关闭由看门狗轮询指针位置决定。
private struct FolderBlankDropDelegate: DropDelegate {
    let store: LauncherStore

    func dropEntered(info: DropInfo) {
        store.noteDragActivity()
        store.folderDragIsActive = false
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        store.noteDragActivity()
        store.folderDragIsActive = false
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        // Entering a tile or re-entering this backdrop supplies the next state.
        // Exit callback ordering is unreliable while the grid is relaid out.
    }

    func performDrop(info: DropInfo) -> Bool {
        store.endDrag(saveLayout: true)
        return true
    }
}

/// 文件夹网格磁贴的拖放委托：支持文件夹内排序与从外部拖入。
private struct FolderEntryDropDelegate: DropDelegate {
    let application: LauncherApplication
    let folderID: UUID
    let tileWidth: CGFloat
    let store: LauncherStore

    func dropEntered(info: DropInfo) {
        // Sorting is driven by the store's row-aware global pointer tracker.
        // SwiftUI destinations move during a reorder and can otherwise send a
        // conflicting update for the adjacent row.
        store.noteDragActivity()
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        store.noteDragActivity()
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        // Reordering moves this destination underneath a stationary pointer
        // and synthesizes an exit. The backdrop or next tile is authoritative.
    }

    func performDrop(info: DropInfo) -> Bool {
        withAnimation(.spring(response: 0.48, dampingFraction: 0.76, blendDuration: 0.12)) {
            store.completeFolderDrop(
                on: application,
                folderID: folderID,
                locationX: info.location.x,
                tileWidth: tileWidth
            )
        }
        return true
    }
}

private struct EntryDropDelegate: DropDelegate {
    let target: LauncherEntry
    let tileWidth: CGFloat
    let store: LauncherStore

    func dropEntered(info: DropInfo) {
        store.updateDrag(over: target, locationX: info.location.x, tileWidth: tileWidth)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        store.updateDrag(over: target, locationX: info.location.x, tileWidth: tileWidth)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        // Target highlighting rebuilds this tile and can synthesize an exit
        // while the pointer is stationary. The page background or a new tile
        // is the authoritative signal that the old hover really ended.
    }

    func performDrop(info: DropInfo) -> Bool {
        withAnimation(.spring(response: 0.48, dampingFraction: 0.76, blendDuration: 0.12)) {
            store.completeDrop(on: target, locationX: info.location.x, tileWidth: tileWidth)
        }
        return true
    }
}

private struct DragPageEdge: View {
    @EnvironmentObject private var store: LauncherStore
    let direction: Int

    var body: some View {
        Color.clear
            .frame(width: 54)
            .contentShape(Rectangle())
            .onDrop(of: [UTType.fileURL, UTType.utf8PlainText], delegate: PageEdgeDropDelegate(direction: direction, store: store))
    }
}

private struct PageEdgeDropDelegate: DropDelegate {
    let direction: Int
    let store: LauncherStore

    func dropEntered(info: DropInfo) {
        store.turnPageDuringDrag(direction: direction)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        store.clearRootDragTarget()
        return DropProposal(operation: .move)
    }
    func performDrop(info: DropInfo) -> Bool {
        store.completeBlankRootDrop()
        return true
    }
}

/// The page backdrop is the authoritative "not over a tile" destination.
/// Using it avoids trusting the false `dropExited` callbacks produced when a
/// highlighted tile is rebuilt by SwiftUI.
private struct RootBlankDropDelegate: DropDelegate {
    let store: LauncherStore

    func dropEntered(info: DropInfo) {
        store.clearRootDragTarget()
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        store.clearRootDragTarget()
        return DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        store.completeBlankRootDrop()
        return true
    }
}

private struct VisualEffect: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return [] }
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}
