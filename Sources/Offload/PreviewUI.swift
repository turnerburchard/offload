import SwiftUI
import AppKit
import OffloadCore

/// Preview & rate: skim the card's embedded raw previews, rate with 0–5. Reads from the SSD copy when a file is already
/// there (keeps the card free for rsync/MD5), otherwise from the card. Never writes to the card or to any photo file.
@MainActor final class Culler: ObservableObject {
    @Published private(set) var groups: [PhotoGroup] = []
    @Published var selectedID: String?
    @Published var minRating = 0
    @Published var autoAdvance = UserDefaults.standard.object(forKey: "cullAutoAdvance") as? Bool ?? false {
        didSet { UserDefaults.standard.set(autoAdvance, forKey: "cullAutoAdvance") }
    }
    @Published private(set) var image: NSImage?
    @Published private(set) var imageFromSSD = false
    @Published private(set) var ratingsChanged = 0          // bumps on every rating change so views re-read the store
    @Published private(set) var sidecarNote: String?
    private(set) var store: RatingStore?
    weak var window: NSWindow?              // the preview window (keys are only handled there)
    private var cardRoot: URL?

    /// The editing SSD's copy of a card file (if the plan has an SSD), set by AppModel.
    var ssdDest: @MainActor (CardFile) -> URL? = { _ in nil }
    var ssdName: @MainActor () -> String? = { nil }

    private let bigCache = NSCache<NSString, NSImage>()
    private let thumbCache = NSCache<NSString, NSImage>()
    private var inflight: Set<String> = []
    private let bigQueue = OperationQueue()
    private let thumbQueue = OperationQueue()
    private let sidecarQueue = DispatchQueue(label: "offload.sidecars")

    init() {
        bigCache.countLimit = 24          // ~1616×1080 each
        thumbCache.countLimit = 3000
        bigQueue.maxConcurrentOperationCount = 2
        thumbQueue.maxConcurrentOperationCount = 2
    }

    /// Called whenever AppModel's scan changes. Keeps the position if it's the same card.
    func update(scan: CardScan?) {
        guard let scan else { groups = []; selectedID = nil; image = nil; store = nil; cardRoot = nil; return }
        let gs = Culling.groups(scan.photos)
        if cardRoot == scan.root && gs.map(\.id) == groups.map(\.id) { return }
        cardRoot = scan.root
        store = RatingStore(cardID: scan.uuid ?? scan.name)
        bigCache.removeAllObjects(); thumbCache.removeAllObjects()
        groups = gs
        selectedID = gs.first?.id
        sidecarNote = nil
        ratingsChanged += 1
        show()
    }

    // MARK: Navigation

    var visible: [PhotoGroup] { guard let store, minRating > 0 else { return groups }; return groups.filter { store[$0] >= minRating } }
    var selected: PhotoGroup? { groups.first { $0.id == selectedID } }
    func rating(_ g: PhotoGroup) -> Int { store?[g] ?? 0 }
    var ratedCount: Int { store?.all.count ?? 0 }

    func move(_ delta: Int) {
        let vis = visible
        guard !vis.isEmpty else { return }
        let i: Int
        if let cur = vis.firstIndex(where: { $0.id == selectedID }) {
            i = min(vis.count - 1, max(0, cur + delta))
        } else {
            // The current photo was filtered out: go to the nearest visible one in that direction.
            let pos = groups.firstIndex { $0.id == selectedID } ?? 0
            let order = Dictionary(uniqueKeysWithValues: groups.enumerated().map { ($1.id, $0) })
            i = delta >= 0 ? (vis.firstIndex { order[$0.id]! > pos } ?? vis.count - 1) : (vis.lastIndex { order[$0.id]! < pos } ?? 0)
        }
        select(vis[i].id)
    }

    func jump(toEnd: Bool) { if let g = toEnd ? visible.last : visible.first { select(g.id) } }

    func select(_ id: String) { guard id != selectedID else { return }; selectedID = id; show() }

    func setFilter(_ n: Int) {
        minRating = n
        if let s = selected, rating(s) < n { move(1) } else { show() }
    }

    func rate(_ stars: Int) {
        guard let g = selected, let store else { return }
        store.set(g, stars)
        ratingsChanged += 1
        writeSidecars([g])
        if autoAdvance { move(1) }
    }

    // MARK: Images

    private func source(_ f: CardFile) -> (URL, fromSSD: Bool) {
        if let d = ssdDest(f), let size = try? d.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(size) == f.size {
            return (d, true)       // rsync renames into place when a file is done, so a full-size file is complete
        }
        return (f.url, false)
    }

    private func show() {
        guard let g = selected else { image = nil; return }
        if let img = bigCache.object(forKey: g.id as NSString) { image = img } else { image = nil; loadBig(g, priority: .veryHigh) }
        imageFromSSD = source(g.primary).fromSSD
        // Prefetch the next few in the current direction of travel (and one back).
        let vis = visible
        if let i = vis.firstIndex(where: { $0.id == g.id }) {
            for j in [i + 1, i + 2, i + 3, i - 1] where vis.indices.contains(j) { loadBig(vis[j], priority: .low) }
        }
    }

    private func loadBig(_ g: PhotoGroup, priority: Operation.QueuePriority) {
        let key = g.id
        guard bigCache.object(forKey: key as NSString) == nil, !inflight.contains(key) else { return }
        inflight.insert(key)
        let url = source(g.primary).0
        let op = BlockOperation {
            let cg = Culling.preview(url, maxPixels: 2560)
            Task { @MainActor in
                self.inflight.remove(key)
                guard let cg else { return }
                let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                self.bigCache.setObject(img, forKey: key as NSString)
                if self.selectedID == key { self.image = img }
            }
        }
        op.queuePriority = priority
        bigQueue.addOperation(op)
    }

    func thumbnail(_ g: PhotoGroup) async -> NSImage? {
        if let t = thumbCache.object(forKey: g.id as NSString) { return t }
        let url = source(g.primary).0
        let cg: CGImage? = await withCheckedContinuation { c in
            thumbQueue.addOperation { c.resume(returning: Culling.preview(url, maxPixels: 240)) }
        }
        guard let cg else { return nil }
        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        thumbCache.setObject(img, forKey: g.id as NSString)
        return img
    }

    // MARK: Lightroom sidecars

    /// Writes sidecars for every rated raw file that's already on the SSD. Called when the SSD copy is verified,
    /// when a run ends and when the preview window opens; single ratings are written as they change.
    func syncSidecars(then done: (@MainActor () -> Void)? = nil) {
        guard let store else { done?(); return }
        writeSidecars(groups.filter { store[$0] > 0 }, then: done)
    }

    private func writeSidecars(_ gs: [PhotoGroup], then done: (@MainActor () -> Void)? = nil) {
        guard let store else { done?(); return }
        let jobs: [(URL, Int)] = gs.filter(\.isRaw).compactMap { g in
            guard let d = ssdDest(g.primary) else { return nil }
            return (d, store[g])
        }
        let drive = ssdName() ?? "the SSD"
        let total = store.all.count
        sidecarQueue.async {
            var other = 0, notThere = 0
            for (photo, stars) in jobs {
                guard FileManager.default.fileExists(atPath: photo.path) else { notThere += 1; continue }
                if (try? Sidecar.write(rating: stars, for: photo)) == .keptOther { other += 1 }
            }
            Task { @MainActor in
                done?()
                guard !jobs.isEmpty || total > 0 else { return }
                var note = notThere > 0 && notThere == jobs.count
                    ? "Ratings are saved in Offload and will be added for Lightroom once these photos are on \(drive)."
                    : "\(total) rated. Ratings are saved next to the raw files on \(drive) (.xmp) and come in when Lightroom imports the folder."
                if other > 0 { note += " \(other) already had an .xmp from another app and were left alone." }
                self.sidecarNote = note
            }
        }
    }
}

// MARK: - Views

struct PreviewView: View {
    @EnvironmentObject var c: Culler
    @State private var monitor: Any?

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                if let img = c.image {
                    Image(nsImage: img).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                } else if c.selected != nil {
                    ProgressView().controlSize(.large).tint(.white)
                } else {
                    Text(c.groups.isEmpty ? "Insert a card to preview its photos." : "No photos with at least \(c.minRating) stars.")
                        .foregroundStyle(.secondary)
                }
            }
            .overlay(alignment: .topLeading) { infoBar }
            .overlay(alignment: .bottom) { StarsView(stars: c.selected.map(c.rating) ?? 0, big: true) { c.rate($0) }.padding(10) }
            Filmstrip().frame(height: 96)
        }
        .background(WindowGrabber { c.window = $0 })
        .toolbar {
            ToolbarItemGroup {
                Picker("Show", selection: Binding(get: { c.minRating }, set: { c.setFilter($0) })) {
                    Text("All").tag(0)
                    ForEach(1...5, id: \.self) { Text(String(repeating: "★", count: $0) + "+").tag($0) }
                }
                .help("Only show photos with at least this many stars")
                Toggle("Auto-advance", isOn: $c.autoAdvance).help("Go to the next photo after rating")
            }
        }
        .onAppear { installKeys(); c.syncSidecars() }
        .onDisappear { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
    }

    @ViewBuilder var infoBar: some View {
        if let g = c.selected {
            let vis = c.visible
            VStack(alignment: .leading, spacing: 2) {
                Text(g.primary.rel + (g.members.count > 1 ? "  +" + g.members.dropFirst().map { $0.url.pathExtension.uppercased() }.joined(separator: " +") : ""))
                    .font(.headline)
                Text("\((vis.firstIndex { $0.id == g.id }).map { "\($0 + 1)" } ?? "–") of \(vis.count)  ·  \(c.imageFromSSD ? "from SSD" : "from card")  ·  \(c.ratedCount) rated")
                    .font(.caption)
                if let note = c.sidecarNote { Text(note).font(.caption2).frame(maxWidth: 420, alignment: .leading) }
                if !g.isRaw { Text("Not a raw file: its rating stays in Offload only.").font(.caption2).foregroundStyle(.orange) }
            }
            .foregroundStyle(.white).shadow(radius: 2)
            .padding(8).background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 6)).padding(10)
        }
    }

    /// ←/→ (or space) to move, Home/End, 0–5 to rate. Window-local, so typing elsewhere in Offload is unaffected.
    private func installKeys() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [c] e in
            guard e.window != nil, e.window === c.window,
                  e.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return e }
            switch e.keyCode {
            case 123, 126: c.move(-1); return nil      // ← ↑
            case 124, 125, 49: c.move(1); return nil   // → ↓ space
            case 115: c.jump(toEnd: false); return nil // Home
            case 119: c.jump(toEnd: true); return nil  // End
            default: break
            }
            if let ch = e.charactersIgnoringModifiers, let n = Int(ch), (0...5).contains(n) { c.rate(n); return nil }
            return e
        }
    }
}

struct StarsView: View {
    let stars: Int
    var big = false
    var tap: ((Int) -> Void)?
    var body: some View {
        HStack(spacing: big ? 4 : 1) {
            ForEach(1...5, id: \.self) { i in
                Image(systemName: i <= stars ? "star.fill" : "star")
                    .foregroundStyle(i <= stars ? .yellow : .white.opacity(big ? 0.5 : 0.35))
                    .onTapGesture { tap?(i == stars ? 0 : i) }      // click the current star again to clear
            }
        }
        .font(big ? .title2 : .system(size: 8))
        .shadow(radius: big ? 2 : 0)
    }
}

struct Filmstrip: View {
    @EnvironmentObject var c: Culler
    var body: some View {
        let _ = c.ratingsChanged
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 4) {
                    ForEach(c.visible) { g in
                        Thumb(group: g, selected: g.id == c.selectedID, stars: c.rating(g)).id(g.id)
                            .onTapGesture { c.select(g.id) }
                    }
                }
                .padding(6)
            }
            .background(Color(white: 0.12))
            .onChange(of: c.selectedID) { _, id in if let id { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id, anchor: .center) } } }
            .onAppear { if let id = c.selectedID { proxy.scrollTo(id, anchor: .center) } }
        }
    }
}

struct Thumb: View {
    @EnvironmentObject var c: Culler
    let group: PhotoGroup
    let selected: Bool
    let stars: Int
    @State private var img: NSImage?
    var body: some View {
        ZStack(alignment: .bottom) {
            if let img { Image(nsImage: img).resizable().aspectRatio(contentMode: .fit) } else { Color(white: 0.2) }
            if stars > 0 { StarsView(stars: stars).padding(2).background(.black.opacity(0.5)) }
        }
        .frame(width: 120, height: 80)
        .border(selected ? Color.accentColor : .clear, width: 3)
        .task(id: group.id) { img = await c.thumbnail(group) }
    }
}

/// Gives the view its NSWindow, so key handling can be limited to the preview window.
struct WindowGrabber: NSViewRepresentable {
    let found: (NSWindow?) -> Void
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { found(v.window) }
        return v
    }
    func updateNSView(_ v: NSView, context: Context) { DispatchQueue.main.async { found(v.window) } }
}
