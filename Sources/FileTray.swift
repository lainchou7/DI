import AppKit
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

/// Files parked on the island: a waypoint between two places, the way a desk tray is.
///
/// The tray remembers where each file is instead of copying it. Parking a 4GB video must
/// cost nothing, and a file should still be exactly where the user left it until they
/// drag it somewhere else. Bookmarks rather than paths, so a file renamed or moved in
/// Finder while it waits is still found.
///
/// Files in Downloads, Desktop and Documents sit behind macOS's privacy protection. A
/// drop hands DI access to those particular files, but only until DI quits; after that,
/// touching them — resolving a bookmark, checking a file still exists, drawing its icon —
/// asks the user again. So the tray never touches a parked file on its own: what it
/// shows after a relaunch comes from what it saved at the drop, and files are looked at
/// again only when the user opens the tray.
@MainActor
final class FileTray: ObservableObject {
    struct Item: Identifiable, Equatable {
        let id = UUID()
        var url: URL
        var bookmark: Data?
        /// The Quick Look thumbnail saved at the drop, in DI's own support folder, so a
        /// relaunch can show the file without reading it.
        var thumbnailName: String?

        var name: String { url.lastPathComponent }
    }

    @Published private(set) var items: [Item] = []
    /// A type icon first, replaced by the Quick Look thumbnail when one exists.
    @Published private(set) var images: [Item.ID: NSImage] = [:]

    private static let defaultsKey = "fileTrayItems"
    private let persists: Bool

    init(persists: Bool = !RenderMode.active) {
        self.persists = persists
        restore()
    }

    func image(for item: Item) -> NSImage {
        images[item.id] ?? Self.typeIcon(for: item.url)
    }

    /// Newest first, so what was just dropped is the first thing in the row. A file that
    /// is already parked is not parked twice. Called only for a drop, while the drop's
    /// access to the files is live, so this is where everything later needs is captured.
    func add(_ urls: [URL]) {
        var known = Set(items.map(\.url.standardizedFileURL.path))
        var added: [Item] = []
        for url in urls where url.isFileURL {
            let file = url.standardizedFileURL
            guard !known.contains(file.path),
                FileManager.default.fileExists(atPath: file.path)
            else { continue }
            known.insert(file.path)
            added.append(Item(url: file, bookmark: try? file.bookmarkData()))
        }
        guard !added.isEmpty else { return }
        items.insert(contentsOf: added, at: 0)
        added.forEach(captureThumbnail)
        save()
    }

    func remove(_ ids: Set<Item.ID>) {
        let leaving = items.filter { ids.contains($0.id) }
        guard !leaving.isEmpty else { return }
        items.removeAll { ids.contains($0.id) }
        ids.forEach { images[$0] = nil }
        leaving.forEach(Self.discardThumbnail)
        save()
    }

    func removeAll() {
        guard !items.isEmpty else { return }
        items.forEach(Self.discardThumbnail)
        items.removeAll()
        images.removeAll()
        save()
    }

    /// Follows files that moved while they waited and lets go of ones that are gone —
    /// deleted, or sitting in the Trash, which to the user is the same thing.
    ///
    /// This reads the parked files, so it runs only when the user opens the tray. After a
    /// relaunch that is the moment macOS may ask about Downloads or Desktop, once, in
    /// front of the thing it is about — never at launch, and never under a drag.
    func refresh() {
        var changed = false
        let refreshed: [Item] = items.compactMap { item in
            var item = item
            if let bookmark = item.bookmark {
                var stale = false
                if let resolved = try? URL(
                    resolvingBookmarkData: bookmark,
                    options: [.withoutUI, .withoutMounting],
                    relativeTo: nil,
                    bookmarkDataIsStale: &stale)
                {
                    if resolved.path != item.url.path {
                        item.url = resolved
                        changed = true
                    }
                    if stale {
                        item.bookmark = try? resolved.bookmarkData()
                        changed = true
                    }
                }
            }
            guard Self.isAvailable(item.url) else {
                changed = true
                Self.discardThumbnail(item)
                return nil
            }
            return item
        }
        guard changed else { return }
        let kept = Set(refreshed.map(\.id))
        images = images.filter { kept.contains($0.key) }
        items = refreshed
        save()
    }

    /// Files moved out of the tray have been put somewhere else, so they are no longer
    /// waiting here; a copy leaves the original in place, and in the tray. The drag's own
    /// answer says which, so this does not need to look at the file to find out.
    func release(_ ids: Set<Item.ID>, after operation: NSDragOperation) {
        guard !operation.intersection([.move, .delete]).isEmpty else { return }
        withAnimation(FileTrayPanel.departureAnimation) { remove(ids) }
    }

    private static func isAvailable(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
            && !url.pathComponents.contains(".Trash")
            && !url.pathComponents.contains(".Trashes")
    }

    /// Chosen by the name's extension alone, so it never reads the file.
    private static func typeIcon(for url: URL) -> NSImage {
        let type = UTType(filenameExtension: url.pathExtension) ?? .data
        return NSWorkspace.shared.icon(for: url.hasDirectoryPath ? .folder : type)
    }

    // MARK: thumbnails

    private static let thumbnailFolder: URL? = {
        guard
            let support = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask
            ).first
        else { return nil }
        let folder = support
            .appendingPathComponent(
                Bundle.main.bundleIdentifier ?? "com.lainchou.di", isDirectory: true)
            .appendingPathComponent("TrayThumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }()

    private func captureThumbnail(for item: Item) {
        images[item.id] = Self.typeIcon(for: item.url)
        let request = QLThumbnailGenerator.Request(
            fileAt: item.url, size: CGSize(width: 44, height: 44), scale: 2,
            representationTypes: .thumbnail)
        let id = item.id
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) {
            [weak self] representation, _ in
            guard let representation else { return }
            let image = representation.nsImage
            let png = NSBitmapImageRep(cgImage: representation.cgImage)
                .representation(using: .png, properties: [:])
            Task { @MainActor in
                guard let self, let index = self.items.firstIndex(where: { $0.id == id })
                else { return }
                self.images[id] = image
                guard let png, let folder = Self.thumbnailFolder else { return }
                let name = "\(UUID().uuidString).png"
                guard (try? png.write(to: folder.appendingPathComponent(name))) != nil else {
                    return
                }
                self.items[index].thumbnailName = name
                self.save()
            }
        }
    }

    private static func cachedThumbnail(for item: Item) -> NSImage? {
        guard let name = item.thumbnailName, let folder = thumbnailFolder else { return nil }
        return NSImage(contentsOf: folder.appendingPathComponent(name))
    }

    private static func discardThumbnail(_ item: Item) {
        guard let name = item.thumbnailName, let folder = thumbnailFolder else { return }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
    }

    // MARK: persistence

    private func save() {
        guard persists else { return }
        let records: [[String: Any]] = items.compactMap { item in
            guard let bookmark = item.bookmark else { return nil }
            var record: [String: Any] = [
                "bookmark": bookmark, "path": item.url.path,
                "directory": item.url.hasDirectoryPath,
            ]
            if let name = item.thumbnailName { record["thumbnail"] = name }
            return record
        }
        DIAppEnvironment.defaults.set(records, forKey: Self.defaultsKey)
    }

    /// Rebuilds the row from what was saved, without opening a single parked file.
    private func restore() {
        guard persists,
            let records = DIAppEnvironment.defaults.array(forKey: Self.defaultsKey)
                as? [[String: Any]]
        else { return }
        items = records.compactMap { record in
            guard let bookmark = record["bookmark"] as? Data,
                let path = record["path"] as? String
            else { return nil }
            // `isDirectory` spelled out: left to itself, URL(fileURLWithPath:) asks the
            // disk whether the path is a folder, which is exactly the visit to avoid.
            return Item(
                url: URL(
                    fileURLWithPath: path,
                    isDirectory: record["directory"] as? Bool ?? false),
                bookmark: bookmark,
                thumbnailName: record["thumbnail"] as? String)
        }
        for item in items {
            images[item.id] = Self.cachedThumbnail(for: item) ?? Self.typeIcon(for: item.url)
        }
    }
}

// MARK: - dragging files back out

/// An AppKit dragging source for parked files.
///
/// SwiftUI's own drag offers the destination a copy only, and never says how a drop
/// ended. The tray needs Finder's ordinary answer instead — move on the same disk, copy
/// across disks, Option to choose — and to know afterwards whether a file left.
struct TrayDragSource: NSViewRepresentable {
    let files: [(url: URL, image: NSImage)]
    var removableCorner: Bool = false
    var onBegan: () -> Void = {}
    var onEnded: (NSDragOperation) -> Void = { _ in }
    var onOpen: (() -> Void)?
    var menu: (() -> NSMenu?)?

    func makeNSView(context: Context) -> TrayDragSourceView {
        let view = TrayDragSourceView()
        update(view)
        return view
    }

    func updateNSView(_ view: TrayDragSourceView, context: Context) {
        update(view)
    }

    private func update(_ view: TrayDragSourceView) {
        view.files = files
        view.removableCorner = removableCorner
        view.onBegan = onBegan
        view.onEnded = onEnded
        view.onOpen = onOpen
        view.menuProvider = menu
    }
}

final class TrayDragSourceView: NSView, NSDraggingSource {
    var files: [(url: URL, image: NSImage)] = []
    /// The tile's remove badge sits over this view's top-trailing corner. Handing that
    /// corner back to SwiftUI is what lets the badge be clicked at all.
    var removableCorner = false
    var onBegan: () -> Void = {}
    var onEnded: (NSDragOperation) -> Void = { _ in }
    var onOpen: (() -> Void)?
    var menuProvider: (() -> NSMenu?)?

    private var mouseDownPoint: NSPoint?
    static let cornerSize: CGFloat = 20

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if removableCorner,
            local.x > bounds.maxX - Self.cornerSize, local.y < bounds.minY + Self.cornerSize
        {
            return nil
        }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        if event.clickCount == 2 {
            mouseDownPoint = nil
            onOpen?()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownPoint, !files.isEmpty else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - start.x, point.y - start.y) >= 4 else { return }
        mouseDownPoint = nil

        let side: CGFloat = 44
        let items = files.enumerated().map { index, file -> NSDraggingItem in
            let item = NSDraggingItem(pasteboardWriter: file.url as NSURL)
            let fan = CGFloat(min(index, 4)) * 5
            item.setDraggingFrame(
                NSRect(x: start.x - side / 2 + fan, y: start.y - side / 2 + fan,
                       width: side, height: side),
                contents: file.image)
            return item
        }
        onBegan()
        let session = beginDraggingSession(with: items, event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = .pile
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownPoint = nil
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        menuProvider?()
    }

    func draggingSession(
        _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        // Nothing to do inside DI itself: dropping a parked file back on the island would
        // only park it again.
        // No `.generic`: Finder then has to answer with a plain move or copy, and that
        // answer is how the tray knows whether a file left without reading the file.
        context == .outsideApplication ? [.copy, .move, .link, .delete] : []
    }

    func draggingSession(
        _ session: NSDraggingSession, endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        onEnded(operation)
    }
}

// MARK: - the tray page

/// The island's tray page: a drop zone while files are being dragged in, and a row of
/// the parked files otherwise. It lives inside the same black shell as the player and
/// is revealed and swallowed by that shell, never floated over it.
struct FileTrayPanel: View {
    @ObservedObject var tray: FileTray
    /// Files are being dragged over the island right now.
    let dropTargeted: Bool
    let topInset: CGFloat
    /// Where files go to reach the tray, said in the empty well. A floating island has no
    /// notch to name: its tray opens for files brought to the top of the display.
    var dropHint = "把文件拖到刘海暂存"
    var onDragOutBegan: () -> Void = {}
    var onDragOutEnded: () -> Void = {}

    /// `dropTargeted`, but only ever changed inside its own short transaction. The page is
    /// laid out against the island's live frame, so an implicit animation keyed on the
    /// drag would also take over those frames whenever the two changed together.
    @State private var highlighted = false

    /// A file landing: quick to arrive, with a small settle past its place. The tiles it
    /// pushes aside move in the same transaction, so the tray reads as one row making
    /// room rather than a list redrawing.
    static let landingAnimation = Animation.spring(response: 0.42, dampingFraction: 0.72)
    /// Leaving has nothing to announce, so it takes no bounce.
    static let departureAnimation = Animation.spring(response: 0.32, dampingFraction: 0.9)

    var body: some View {
        ZStack(alignment: .top) {
            // Header and row stay mounted while the tray is empty. A tile's landing only
            // plays inside a row that already exists: inserted together with its row, the
            // whole row would fade in and the first file would simply appear.
            VStack(alignment: .leading, spacing: 8) {
                header
                row
            }
            .opacity(tray.items.isEmpty ? 0 : 1)
            .allowsHitTesting(!tray.items.isEmpty)

            // An empty tray is only a drop target, as in the reference. When the first
            // file lands the well recedes into the panel instead of being cut away.
            if tray.items.isEmpty {
                dropZone
                    .transition(
                        .asymmetric(
                            // Returning after a clear, it waits for the files to be gone
                            // rather than drawing its mark through them.
                            insertion: AnyTransition.opacity
                                .combined(with: .scale(scale: 0.97))
                                .animation(.easeOut(duration: 0.24).delay(0.16)),
                            // Leaving as files land, it is out of the way before they
                            // arrive.
                            removal: AnyTransition.opacity
                                .combined(with: .scale(scale: 0.94))
                                .animation(.easeOut(duration: 0.14))))
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, topInset)
        .padding(.bottom, 12)
        // Laid out against the island's live frame rather than pinned at its open size: as
        // the shell grows the well grows inside it, and as it shrinks the well shrinks,
        // instead of the shell's edge wiping across a picture that never moves.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear { highlighted = dropTargeted }
        .onChange(of: dropTargeted) { _, targeted in
            withAnimation(.spring(response: 0.3, dampingFraction: 0.72)) {
                highlighted = targeted
            }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "tray.fill")
                .font(.system(size: 11, weight: .semibold))
            Text("托盘")
                .font(.system(size: 12.5, weight: .semibold))
            Text("\(tray.items.count)")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.45))
                .contentTransition(.numericText(value: Double(tray.items.count)))
            Spacer(minLength: 8)
            TrayTextButton(title: "清空") {
                withAnimation(Self.departureAnimation) { tray.removeAll() }
            }
            .accessibilityLabel("清空托盘")
            .opacity(highlighted ? 0 : 1)
            .allowsHitTesting(!dropTargeted)
        }
        .foregroundStyle(.white.opacity(0.9))
        .frame(height: 18)
    }

    private var row: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(tray.items.enumerated()), id: \.element.id) { index, item in
                        TrayItemTile(
                            item: item, image: tray.image(for: item),
                            onRemove: {
                                withAnimation(Self.departureAnimation) { tray.remove([item.id]) }
                            },
                            onDragOutBegan: onDragOutBegan,
                            onDragOutEnded: { operation in
                                onDragOutEnded()
                                tray.release([item.id], after: operation)
                            })
                            .id(item.id)
                            .transition(Self.tileTransition(index: index))
                    }
                }
                .padding(.vertical, 2)
            }
            // New files land at the front. If the row had been scrolled along, bring the
            // front back so the landing is actually seen.
            .onChange(of: tray.items.first?.id) { _, first in
                guard let first else { return }
                withAnimation(Self.landingAnimation) { proxy.scrollTo(first, anchor: .leading) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .overlay {
            // Dropping onto a tray that already holds files keeps the files in view; the
            // dashed edge alone says the drop will land.
            dropOutline(active: true)
                .opacity(highlighted ? 1 : 0)
        }
    }

    /// A file falls into its place: from a little above, smaller, and transparent. It waits
    /// a beat so the tiles already there have started making room — landing on the same
    /// frame drew it over a tile that had not moved yet — and files dropped together land
    /// one after another rather than as a single block.
    private static func tileTransition(index: Int) -> AnyTransition {
        .asymmetric(
            insertion: AnyTransition.opacity
                .combined(with: .scale(scale: 0.6))
                .combined(with: .offset(y: -10))
                .animation(landingAnimation.delay(0.08 + Double(min(index, 6)) * 0.045)),
            removal: AnyTransition.opacity
                .combined(with: .scale(scale: 0.7))
                .animation(departureAnimation))
    }

    /// The reference's drop target: a dashed well with the tray mark in it.
    private var dropZone: some View {
        ZStack {
            dropOutline(active: highlighted)
            VStack(spacing: 6) {
                Image(systemName: "tray.fill")
                    .font(.system(size: 20, weight: .medium))
                    // The tray rises a touch toward a file held over it.
                    .scaleEffect(highlighted ? 1.1 : 1)
                    .offset(y: highlighted ? -1.5 : 0)
                Text(highlighted ? "托盘" : dropHint)
                    .font(.system(size: 12, weight: .semibold))
                    .contentTransition(.opacity)
            }
            .foregroundStyle(.white.opacity(highlighted ? 0.88 : 0.5))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }

    private func dropOutline(active: Bool) -> some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(.white.opacity(active ? 0.06 : 0))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(
                        .white.opacity(active ? 0.5 : 0.22),
                        style: StrokeStyle(lineWidth: 1.2, dash: [5, 4])))
            .allowsHitTesting(false)
    }
}

private struct TrayItemTile: View {
    let item: FileTray.Item
    let image: NSImage
    let onRemove: () -> Void
    let onDragOutBegan: () -> Void
    let onDragOutEnded: (NSDragOperation) -> Void

    @State private var hovering = false

    var body: some View {
        VStack(spacing: 5) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 42, height: 42)
            Text(item.name)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white.opacity(0.8))
                .lineLimit(2)
                .truncationMode(.middle)
                .multilineTextAlignment(.center)
                .frame(width: 62, height: 26, alignment: .top)
        }
        .frame(width: 66, height: 78)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.white.opacity(hovering ? 0.09 : 0)))
        .overlay {
            TrayDragSource(
                files: [(item.url, image)],
                removableCorner: hovering,
                onBegan: onDragOutBegan,
                onEnded: onDragOutEnded,
                onOpen: { NSWorkspace.shared.open(item.url) },
                menu: { contextMenu })
        }
        .overlay(alignment: .topTrailing) {
            if hovering {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.9))
                        .frame(width: 16, height: 16)
                        .background(Circle().fill(Color(white: 0.32)))
                }
                .buttonStyle(.plain)
                .padding(2)
                .transition(.scale(scale: 0.6).combined(with: .opacity))
                .accessibilityLabel("从托盘移除 \(item.name)")
            }
        }
        // Hover comes from SwiftUI's own tracking on the island's hosting view, the same
        // path every other hover on the island uses. A tracking area on the tile's own
        // AppKit view, tried first, did not report the pointer until after a click.
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.14), value: hovering)
        .help(item.url.path)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(item.name)
    }

    private var contextMenu: NSMenu {
        let menu = NSMenu()
        menu.addItem(TrayMenuItem(title: "打开") { NSWorkspace.shared.open(item.url) })
        menu.addItem(TrayMenuItem(title: "在访达中显示") {
            NSWorkspace.shared.activateFileViewerSelecting([item.url])
        })
        menu.addItem(.separator())
        menu.addItem(TrayMenuItem(title: "从托盘移除", action: onRemove))
        return menu
    }
}

private struct TrayTextButton: View {
    let title: String
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(hovering ? 0.85 : 0.5))
                .padding(.horizontal, 7)
                .frame(height: 18)
                .background(
                    Capsule().fill(.white.opacity(hovering ? 0.1 : 0)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.14), value: hovering)
    }
}

/// A menu item that carries its own closure, so a SwiftUI tile can build a context menu
/// without a responder-chain target.
private final class TrayMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, action handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    @objc private func run() {
        handler()
    }
}
