import SwiftUI
import Perception
import PDFKit
import UIKit
import PhotosUI
import VisionKit
import UniformTypeIdentifiers

// MARK: - 笔记: a local document library (blank or imported pages, ink, images, text boxes).

struct NoteItem: Codable, Identifiable, Hashable {
    var id: String = UUID().uuidString
    var kind: String            // text | image
    /// Position and size as fractions of the page width (y and h too, so boxes keep their shape).
    var x: Double
    var y: Double
    var w: Double
    var h: Double
    var text: String? = nil
    var file: String? = nil
}

struct NotePage: Codable, Identifiable, Hashable {
    var id: String = UUID().uuidString
    var src: Int? = nil          // page index in base.pdf; nil = blank page
    var style: String = "blank"  // blank | lined | grid | dotted
    var size: [Double] = [595, 842]
    var items: [NoteItem] = []
    var aspect: Double { size[1] / max(1, size[0]) }
}

struct NoteDoc: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var folder: String = ""
    var created: Double
    var modified: Double
    var pages: [NotePage] = []
    var hasBase = false
    /// Bookmarked pages: page id → name ("" = default name). Optional so older notes decode unchanged.
    var marks: [String: String]? = nil
}

struct NoteSummary: Codable, Hashable { var id: String; var title: String; var folder: String; var pages: Int; var modified: Double }

enum NotePaper: String, CaseIterable, Identifiable {
    case blank, lined, grid, dotted
    var id: String { rawValue }
    var name: String {
        switch self { case .blank: return "空白"; case .lined: return "横线"; case .grid: return "方格"; case .dotted: return "点阵" }
    }
}

@Perceptible
final class NoteStore {
    static let shared = NoteStore()
    var docs: [String: NoteDoc] = [:]
    var remote: [String: NoteSummary] = [:]

    static var root: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("notes", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    static func dir(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }
    static func baseURL(_ id: String) -> URL { dir(id).appendingPathComponent("base.pdf") }
    static func imgURL(_ id: String, _ f: String) -> URL { dir(id).appendingPathComponent("img", isDirectory: true).appendingPathComponent(f) }
    static func inkKey(_ id: String, _ page: String) -> String { "note:" + id + ":" + page }

    private var bases: [String: PDFDocument] = [:]
    private var images: [String: UIImage] = [:]

    init() {
        for d in (try? FileManager.default.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: nil)) ?? [] {
            if let data = try? Data(contentsOf: d.appendingPathComponent("meta.json")), let n = try? JSONDecoder().decode(NoteDoc.self, from: data) { docs[n.id] = n }
        }
        if let d = UserDefaults.standard.data(forKey: "note.remote"), let r = try? JSONDecoder().decode([String: NoteSummary].self, from: d) { remote = r }
    }
    var sorted: [NoteDoc] { docs.values.sorted { $0.modified > $1.modified } }
    /// Folder paths ("A", "A/B"); empty folders persist.
    var folderList: [String] = (UserDefaults.standard.stringArray(forKey: "notes.folders") ?? []) { didSet { UserDefaults.standard.set(folderList, forKey: "notes.folders") } }
    var folders: [String] {
        var all = Set(folderList)
        for d in docs.values where !d.folder.isEmpty {
            var p = ""
            for c in d.folder.split(separator: "/") { p = p.isEmpty ? String(c) : p + "/" + c; all.insert(p) }
        }
        return all.sorted()
    }
    func children(_ parent: String) -> [String] {
        folders.filter { f in parent.isEmpty ? !f.contains("/") : (f.hasPrefix(parent + "/") && !f.dropFirst(parent.count + 1).contains("/")) }
    }
    static func leaf(_ f: String) -> String { String(f.split(separator: "/").last ?? "") }
    func addFolder(_ parent: String, _ name: String) {
        let n = name.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "/", with: "-")
        guard !n.isEmpty else { return }
        let p = parent.isEmpty ? n : parent + "/" + n
        if !folderList.contains(p) { folderList.append(p) }
    }
    func renameFolder(_ f: String, _ name: String) {
        let n = name.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "/", with: "-")
        guard !n.isEmpty else { return }
        let parent = f.split(separator: "/").dropLast().joined(separator: "/")
        let to = parent.isEmpty ? n : parent + "/" + n
        func map(_ x: String) -> String { x == f ? to : (x.hasPrefix(f + "/") ? to + x.dropFirst(f.count) : x) }
        folderList = folderList.map(map)
        if !folderList.contains(to) { folderList.append(to) }
        for d in docs.values where d.folder == f || d.folder.hasPrefix(f + "/") { update(d.id) { $0.folder = map($0.folder) } }
    }
    func deleteFolder(_ f: String, deleteNotes: Bool) {
        folderList.removeAll { $0 == f || $0.hasPrefix(f + "/") }
        for d in docs.values where d.folder == f || d.folder.hasPrefix(f + "/") {
            if deleteNotes { delete(d.id) } else { update(d.id) { $0.folder = "" } }
        }
    }

    func save(_ n: NoteDoc, touch: Bool = true) {
        var n = n
        if touch { n.modified = Date().timeIntervalSince1970 }
        docs[n.id] = n
        try? FileManager.default.createDirectory(at: Self.dir(n.id), withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(n) { try? d.write(to: Self.dir(n.id).appendingPathComponent("meta.json"), options: .atomic) }
    }
    func update(_ id: String, _ f: (inout NoteDoc) -> Void) {
        guard var n = docs[id] else { return }
        f(&n); save(n)
    }

    func createBlank(title: String, style: NotePaper, size: [Double], pages: Int) -> NoteDoc {
        let now = Date().timeIntervalSince1970
        var n = NoteDoc(id: UUID().uuidString, title: title, created: now, modified: now)
        n.pages = (0..<max(1, pages)).map { _ in NotePage(style: style.rawValue, size: size) }
        save(n)
        Task { await SyncManager.shared.sync() }
        return n
    }
    func createFrom(title: String, pdf: PDFDocument) -> NoteDoc {
        let now = Date().timeIntervalSince1970
        var n = NoteDoc(id: UUID().uuidString, title: title, created: now, modified: now, hasBase: true)
        try? FileManager.default.createDirectory(at: Self.dir(n.id), withIntermediateDirectories: true)
        PDFFile.save(pdf, to: Self.baseURL(n.id))
        let known = PageSizes.get(pdf.documentURL)   // read in the background during import
        n.pages = (0..<pdf.pageCount).map { i in
            let b = known.flatMap { $0.indices.contains(i) ? CGRect(origin: .zero, size: $0[i]) : nil } ?? pdf.page(at: i)?.bounds(for: .mediaBox) ?? CGRect(x: 0, y: 0, width: 595, height: 842)
            return NotePage(src: i, size: [Double(b.width), Double(b.height)])
        }
        save(n)
        Task { await SyncManager.shared.sync() }
        return n
    }
    func delete(_ id: String) {
        if let n = docs[id] { for p in n.pages { try? FileManager.default.removeItem(at: PDFInk.dir(Self.inkKey(id, p.id))) } }
        try? FileManager.default.removeItem(at: Self.dir(id))
        docs[id] = nil; bases[id] = nil
        remote[id] = nil; saveRemote()
    }
    func deletePage(_ id: String, _ pid: String) {
        try? FileManager.default.removeItem(at: PDFInk.dir(Self.inkKey(id, pid)))
        update(id) { $0.pages.removeAll { $0.id == pid }; $0.marks?[pid] = nil }
    }
    func size(_ id: String) -> Int {
        var n = 0
        let fm = FileManager.default
        var dirs = [Self.dir(id), Self.dir(id).appendingPathComponent("img")]
        for p in docs[id]?.pages ?? [] { dirs.append(PDFInk.dir(Self.inkKey(id, p.id))) }
        for d in dirs {
            for f in (try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.fileSizeKey])) ?? [] {
                n += (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            }
        }
        return n
    }

    func base(_ id: String) -> PDFDocument? {
        if let b = bases[id] { return b }
        let b = PDFDocument(url: Self.baseURL(id)); bases[id] = b; return b
    }
    func addImage(_ id: String, _ im: UIImage) -> String? {
        let f = UUID().uuidString + ".jpg"
        let u = Self.imgURL(id, f)
        try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        let scaled = Self.downscale(im, max: 2000)
        guard let d = scaled.jpegData(compressionQuality: 0.85), (try? d.write(to: u)) != nil else { return nil }
        images[id + "/" + f] = scaled
        return f
    }
    func image(_ id: String, _ f: String?) -> UIImage? {
        guard let f else { return nil }
        if let i = images[id + "/" + f] { return i }
        let i = UIImage(contentsOfFile: Self.imgURL(id, f).path); images[id + "/" + f] = i; return i
    }
    static func downscale(_ im: UIImage, max m: CGFloat) -> UIImage {
        let s = min(1, m / max(im.size.width, im.size.height))
        if s >= 1 { return im }
        let size = CGSize(width: im.size.width * s, height: im.size.height * s)
        return UIGraphicsImageRenderer(size: size).image { _ in im.draw(in: CGRect(origin: .zero, size: size)) }
    }

    // Sync: summaries only.
    func collect() -> [String: String] {
        var o: [String: String] = [:]
        for n in docs.values {
            let s = NoteSummary(id: n.id, title: n.title, folder: n.folder, pages: n.pages.count, modified: n.modified)
            if let d = try? JSONEncoder().encode(s), let t = String(data: d, encoding: .utf8) { o["note/" + n.id] = t }
        }
        return o
    }
    func apply(_ id: String, _ v: String?, deleted: Bool) {
        if deleted { remote[id] = nil; saveRemote(); return }     // never deletes local files
        guard let v, let s = try? JSONDecoder().decode(NoteSummary.self, from: Data(v.utf8)) else { return }
        if var n = docs[id] {
            if s.modified > n.modified + 1 && (n.title != s.title || n.folder != s.folder) {
                n.title = s.title; n.folder = s.folder; n.modified = s.modified; save(n, touch: false)
            }
        } else { remote[id] = s; saveRemote() }
    }
    private func saveRemote() { if let d = try? JSONEncoder().encode(remote) { UserDefaults.standard.set(d, forKey: "note.remote") } }
}

// MARK: - Rendering

enum NoteRender {
    static let logicalWidth: CGFloat = 1000

    static func drawPaper(_ style: String, in r: CGRect, _ cg: CGContext) {
        UIColor.white.setFill(); cg.fill(r)
        let step = r.width / 28
        cg.setStrokeColor(UIColor(white: 0.78, alpha: 1).cgColor)
        cg.setLineWidth(max(0.5, r.width / 1400))
        switch style {
        case "lined":
            var y = step * 3
            while y < r.height - step { cg.move(to: CGPoint(x: step, y: y)); cg.addLine(to: CGPoint(x: r.width - step, y: y)); y += step * 1.2 }
            cg.strokePath()
        case "grid":
            var x: CGFloat = 0
            while x <= r.width { cg.move(to: CGPoint(x: x, y: 0)); cg.addLine(to: CGPoint(x: x, y: r.height)); x += step }
            var y: CGFloat = 0
            while y <= r.height { cg.move(to: CGPoint(x: 0, y: y)); cg.addLine(to: CGPoint(x: r.width, y: y)); y += step }
            cg.strokePath()
        case "dotted":
            cg.setFillColor(UIColor(white: 0.6, alpha: 1).cgColor)
            let d = max(1.2, r.width / 500)
            var y = step
            while y < r.height { var x = step; while x < r.width { cg.fillEllipse(in: CGRect(x: x - d / 2, y: y - d / 2, width: d, height: d)); x += step }; y += step }
        default: break
        }
    }

    /// Page background only (PDF page or paper), `width` px wide.
    /// Backgrounds cached per page + width bucket (zoom steps are powers of 2), so zooming back and forth doesn't re-render.
    private static let bgCache: NSCache<NSString, UIImage> = { let c = NSCache<NSString, UIImage>(); c.totalCostLimit = 300_000_000; return c }()
    static func cachedBackground(_ id: String, _ p: NotePage, width: CGFloat) -> UIImage {
        let key = "\(id)|\(p.id)|\(p.src ?? -1)|\(p.style)|\(Int(width))" as NSString
        if let im = bgCache.object(forKey: key) { return im }
        let im = background(id, p, width: width)
        bgCache.setObject(im, forKey: key, cost: Int(im.size.width * im.size.height * im.scale * im.scale * 4))
        return im
    }
    static func cachedOnly(_ id: String, _ p: NotePage, width: CGFloat) -> UIImage? {
        bgCache.object(forKey: "\(id)|\(p.id)|\(p.src ?? -1)|\(p.style)|\(Int(width))" as NSString)
    }
    /// One serial queue for page renders, so PDFKit never draws the same document on two threads at once.
    static let renderQ = DispatchQueue(label: "note.render", qos: .userInitiated)
    /// Only touched on renderQ.
    nonisolated(unsafe) private static var qBases: [String: PDFDocument?] = [:]
    static func renderOffMain(_ id: String, _ p: NotePage, width: CGFloat) async -> UIImage {
        // The queue has its OWN PDFDocument per note: PDFKit documents are not thread-safe, and drawing the main
        // thread's shared copy here while the main window / pad drew it too crashed right after an import.
        let url = NoteStore.baseURL(id)
        return await withCheckedContinuation { c in
            renderQ.async {
                let base: PDFDocument? = p.src == nil ? nil : (qBases[id] ?? { let d = PDFDocument(url: url); qBases[id] = d; return d }())
                let key = "\(id)|\(p.id)|\(p.src ?? -1)|\(p.style)|\(Int(width))" as NSString
                if let im = bgCache.object(forKey: key) { c.resume(returning: im); return }
                let im = background(id, p, width: width, base: base)
                bgCache.setObject(im, forKey: key, cost: Int(im.size.width * im.size.height * im.scale * im.scale * 4))
                if width > 300 {   // keep a small copy for placeholders
                    let small = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 300 * p.aspect), format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }()).image { _ in im.draw(in: CGRect(x: 0, y: 0, width: 300, height: 300 * p.aspect)) }
                    bgCache.setObject(small, forKey: "\(id)|\(p.id)|\(p.src ?? -1)|\(p.style)|300" as NSString, cost: 300 * Int(300 * p.aspect) * 4)
                }
                c.resume(returning: im)
            }
        }
    }
    static func background(_ id: String, _ p: NotePage, width: CGFloat) -> UIImage {
        background(id, p, width: width, base: p.src != nil ? NoteStore.shared.base(id) : nil)
    }
    static func background(_ id: String, _ p: NotePage, width: CGFloat, base: PDFDocument?) -> UIImage {
        let size = CGSize(width: width, height: width * p.aspect)
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1   // width is already in pixels
        return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            let cg = ctx.cgContext
            if let s = p.src, let pg = base?.page(at: s) {
                UIColor.white.setFill(); cg.fill(CGRect(origin: .zero, size: size))
                let b = pg.bounds(for: .mediaBox)
                let k = width / max(1, b.width)
                cg.saveGState(); cg.translateBy(x: 0, y: size.height); cg.scaleBy(x: k, y: -k)
                pg.draw(with: .mediaBox, to: cg); cg.restoreGState()
            } else {
                drawPaper(p.style, in: CGRect(origin: .zero, size: size), cg)
            }
        }
    }

    static func textImage(_ s: String, width: CGFloat, height: CGFloat) -> NSAttributedString {
        let plain = s.replacingOccurrences(of: "$$", with: "").replacingOccurrences(of: "$", with: "")
            .replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "\\\\", with: " ")
        return NSAttributedString(string: plain, attributes: [.font: UIFont.systemFont(ofSize: max(8, width / 42)), .foregroundColor: UIColor.black])
    }

    /// Items (images and text boxes) and ink drawn in a page rect.
    static func overlay(_ id: String, _ p: NotePage, in r: CGRect, text: Bool = true) {
        let W = r.width
        for it in p.items {
            let f = CGRect(x: r.minX + it.x * W, y: r.minY + it.y * W, width: it.w * W, height: it.h * W)
            if it.kind == "image", let im = NoteStore.shared.image(id, it.file) { im.draw(in: f) }
            else if it.kind == "text", text, let t = it.text { textImage(t, width: W, height: f.height).draw(with: f, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil) }
        }
        ImpExport.drawInk(NoteStore.inkKey(id, p.id), 0, in: r)
    }

    static func flat(_ id: String, _ p: NotePage, width: CGFloat) -> UIImage {
        let bg = background(id, p, width: width)
        return UIGraphicsImageRenderer(size: bg.size).image { _ in
            bg.draw(at: .zero)
            overlay(id, p, in: CGRect(origin: .zero, size: bg.size))
        }
    }

    static func annotated(_ p: NotePage, _ id: String) -> Bool {
        !p.items.isEmpty || PDFInk.exists(NoteStore.inkKey(id, p.id), 0)
    }

    static func pageText(_ id: String, _ p: NotePage) -> String {
        var s = ""
        if let i = p.src, let t = NoteStore.shared.base(id)?.page(at: i)?.string { s += t.trimmingCharacters(in: .whitespacesAndNewlines) }
        for it in p.items where it.kind == "text" { if let t = it.text, !t.isEmpty { s += (s.isEmpty ? "" : "\n") + "［文本框］" + t } }
        return s
    }
}

// MARK: - Library

struct NotesLibraryView: View {
    var folder = ""
    @State private var store = NoteStore.shared
    @State private var newFolder = false
    @State private var renameFolder: String?
    @State private var deleteFolder: String?
    @State private var search = ""
    @State private var selection = Set<String>()
    @State private var edit: EditMode = .inactive
    @State private var confirm: [String] = []
    @State private var picker: ImportSource?
    @State private var photoItems: [Data] = []
    @State private var pending: PendingDoc?
    @State private var showNew = false
    @State private var rename: NoteDoc?
    @State private var moving: NoteDoc?
    @State private var field = ""
    @State private var error: String?
    @State private var open: String?
    /// Files-style view options (remembered): 图标 / 列表, sort, group by date.
    @AppStorage("notes.view") private var viewMode = "list"
    @AppStorage("notes.sort") private var sortKey = "date"
    @AppStorage("notes.group") private var grouped = false

    private var shown: [NoteDoc] {
        let q = search.trimmingCharacters(in: .whitespaces)
        let base: [NoteDoc]
        if !q.isEmpty { base = store.sorted.filter { $0.title.localizedCaseInsensitiveContains(q) && ($0.folder == folder || $0.folder.hasPrefix(folder.isEmpty ? "" : folder + "/")) } }
        else { base = store.sorted.filter { $0.folder == folder } }
        switch sortKey {
        case "name": return base.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case "size": return base.sorted { $0.pages.count > $1.pages.count }
        case "created": return base.sorted { $0.created > $1.created }
        default: return base
        }
    }
    private var groups: [(String, [NoteDoc])] {
        guard !shown.isEmpty else { return [] }
        guard grouped else { return [("", shown)] }
        return FileViewOptions.dateGroups(shown) { $0.modified }
    }

    @ViewBuilder private var folderSection: some View {
        if search.isEmpty && !store.children(folder).isEmpty {
            Section {
                ForEach(store.children(folder), id: \.self) { f in WithPerceptionTracking {
                    NavigationLink { WithPerceptionTracking { NotesLibraryView(folder: f) 
}} label: {
                        HStack {
                            Label(NoteStore.leaf(f), systemImage: "folder.fill")
                            Spacer()
                            Text(String(count(f))).foregroundStyle(.secondary)
                        }
                    }
                    .cwDropStrings { ids in dropNotes(ids, f) }
                    .contextMenu {
                        Button { field = NoteStore.leaf(f); renameFolder = f } label: { Label("重命名文件夹", systemImage: "pencil") }
                        Button(role: .destructive) { deleteFolder = f } label: { Label("删除文件夹", systemImage: "trash") }
                    }
                    .swipeActions { Button("删除", role: .destructive) { deleteFolder = f } }
                
}}
            }
            .listRowBackground(Color.cardBackground)
        }
    }
    private func count(_ f: String) -> Int { store.docs.values.filter { $0.folder == f || $0.folder.hasPrefix(f + "/") }.count }
    private func dropNotes(_ ids: [String], _ f: String) -> Bool {
        for id in ids { store.update(id) { $0.folder = f } }
        sync(); return !ids.isEmpty
    }

    @ViewBuilder private var notesHeader: some View { if !store.children(folder).isEmpty { Text("笔记") } }
    private func noteRow(_ n: NoteDoc) -> some View {
        NavigationLink { WithPerceptionTracking { NoteDocView(id: n.id) 
}} label: { row(n) }
            .tag(n.id)
            .cwDraggable(n.id)
            .swipeActions { Button("删除", role: .destructive) { confirm = [n.id] } }
            .contextMenu { noteMenu(n) }
    }
    @ViewBuilder private func noteMenu(_ n: NoteDoc) -> some View {
        Button { field = n.title; rename = n } label: { Label("重命名", systemImage: "pencil") }
        Button { field = n.folder; moving = n } label: { Label("移到文件夹", systemImage: "folder") }
        Button(role: .destructive) { confirm = [n.id] } label: { Label("删除", systemImage: "trash") }
    }

    private var remoteSorted: [NoteSummary] { store.remote.values.sorted { $0.modified > $1.modified } }
    @ViewBuilder private var remoteSection: some View {
        if !store.remote.isEmpty && search.isEmpty && folder.isEmpty {
            Section("其他设备") {
                ForEach(remoteSorted, id: \.id) { s in WithPerceptionTracking {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.title)
                        Text("\(s.pages) 页 · 文件在其他设备上").font(.caption).foregroundStyle(.secondary)
                    }
                
}}
            }
            .listRowBackground(Color.cardBackground)
        }
    }

    private var gridView: some View {
        ScrollView {
            ImportPendingRows()
            if store.docs.isEmpty && folder.isEmpty {
                ContentUnavailableView("还没有笔记", systemImage: "note.text", description: Text("右上角 + 新建空白笔记，或导入 PDF、照片、扫描。")).padding(.top, 60)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 200), spacing: 22, alignment: .top)], alignment: .leading, spacing: 26) {
                if search.isEmpty {
                    ForEach(store.children(folder), id: \.self) { f in WithPerceptionTracking {
                        NavigationLink { WithPerceptionTracking { NotesLibraryView(folder: f) 
}} label: {
                            FileGridCell(title: NoteStore.leaf(f), subtitle: "\(count(f)) 项") {
                                Image(systemName: "folder.fill").resizable().scaledToFit().foregroundStyle(Color.accentColor.cwGradient).padding(18)
                            }
                        }
                        .buttonStyle(.plain)
                        .cwDropStrings { ids in dropNotes(ids, f) }
                        .contextMenu {
                            Button { field = NoteStore.leaf(f); renameFolder = f } label: { Label("重命名文件夹", systemImage: "pencil") }
                            Button(role: .destructive) { deleteFolder = f } label: { Label("删除文件夹", systemImage: "trash") }
                        }
                    
}}
                }
                ForEach(groups, id: \.0) { g in WithPerceptionTracking {
                    Section {
                        ForEach(g.1) { n in WithPerceptionTracking { gridCell(n) 
}}
                    } header: {
                        if !g.0.isEmpty { Text(g.0).font(.title3.bold()).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8) }
                    }
                
}}
            }
            .padding(20)
        }
        .cwScrollContentBackgroundHidden()
        .background(Color.appBackground)
    }
    @ViewBuilder private func gridCell(_ n: NoteDoc) -> some View {
        let sel = selection.contains(n.id)
        let cell = FileGridCell(title: n.title, subtitle: Date(timeIntervalSince1970: n.modified).formatted(date: .numeric, time: .shortened) + " · \(n.pages.count) 页", selected: edit == .active ? sel : nil) {
            NoteGridThumb(doc: n)
        }
        if edit == .active {
            Button { if sel { selection.remove(n.id) } else { selection.insert(n.id) } } label: { cell }.buttonStyle(.plain)
        } else {
            NavigationLink { WithPerceptionTracking { NoteDocView(id: n.id) 
}} label: { cell }
                .buttonStyle(.plain)
                .cwDraggable(n.id)
                .contextMenu { noteMenu(n) }
        }
    }

    @ViewBuilder private var content: some View {
        if viewMode == "grid" { gridView } else { listView }
    }

    private var listView: some View {
        List(selection: $selection) {
            ImportPendingRows()
            folderSection
            if store.docs.isEmpty && folder.isEmpty {
                ContentUnavailableView("还没有笔记", systemImage: "note.text", description: Text("右上角 + 新建空白笔记，或导入 PDF、照片、扫描。"))
                    .listRowBackground(Color.clear)
            }
            ForEach(groups, id: \.0) { g in WithPerceptionTracking {
                Section {
                    ForEach(g.1) { n in WithPerceptionTracking { noteRow(n) 
}}
                } header: { if g.0.isEmpty { notesHeader } else { Text(g.0) } }
                .listRowBackground(Color.cardBackground)
            
}}
            remoteSection
        }
        .environment(\.editMode, $edit)
        .appList()
    }
    private var browser: some View {
        content
        .searchable(text: $search, prompt: "搜索标题")
        .navigationTitle(folder.isEmpty ? "笔记" : NoteStore.leaf(folder))
        .cwNavigationDestination(item: $open) { NoteDocView(id: $0) }
    }

    @ToolbarContentBuilder private var bar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button { showNew = true } label: { Label("新建空白笔记", systemImage: "doc.badge.plus") }
                Button { field = ""; newFolder = true } label: { Label("新建文件夹", systemImage: "folder.badge.plus") }
                Button { picker = .files } label: { Label("导入文件（PDF / 图片）", systemImage: "folder") }
                Button { picker = .photos } label: { Label("从照片", systemImage: "photo.on.rectangle") }
                if VNDocumentCameraViewController.isSupported { Button { picker = .scan } label: { Label("扫描纸本", systemImage: "doc.viewfinder") } }
            } label: { Image(systemName: "plus") }
        }
        ToolbarItem(placement: .primaryAction) {
            FileViewOptions(mode: $viewMode, sort: $sortKey, grouped: $grouped, sorts: [("date", "修改日期"), ("created", "创建日期"), ("name", "名称"), ("size", "大小（页数）")])
        }
        if edit == .active {
            ToolbarItem(placement: .confirmationAction) { Button("完成") { withAnimation { edit = .inactive; selection = [] } }.bold() }
        } else {
            ToolbarItem(placement: .primaryAction) { Button { field = ""; newFolder = true } label: { Label("新建文件夹", systemImage: "folder.badge.plus") } }
            ToolbarItem(placement: .primaryAction) { Button("选择") { withAnimation { edit = .active; selection = [] } }.foregroundStyle(.primary) }
        }
        if edit == .active && !selection.isEmpty {
            ToolbarItem(placement: .bottomBar) { Button("删除 \(selection.count) 份", role: .destructive) { confirm = Array(selection) } }
        }
    }

    private var core: some View {
        browser
            .toolbar { bar }
        .confirmationDialog("删除 \(confirm.count) 份笔记？页面、手写、图片和文本框都会从这台设备删除。", isPresented: Binding(get: { !confirm.isEmpty }, set: { if !$0 { confirm = [] } }), titleVisibility: .visible) {
            Button("删除", role: .destructive) { confirm.forEach { store.delete($0) }; confirm = []; selection = [] }
        }
        .importPickers(source: $picker, photos: $photoItems, separate: true) { doc, err in
            if let doc {
                let t = (doc.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    ?? "笔记 " + Date().formatted(date: .numeric, time: .omitted)
                let n = store.createFrom(title: t, pdf: doc); store.update(n.id) { $0.folder = folder }; open = n.id
            } else if let err { error = err }
        }
        .sheet(isPresented: $showNew) { CWNavigationStack { NoteNewSheet { id in showNew = false; if let id { store.update(id) { $0.folder = folder }; open = id } } } }
    }

    var body: some View { WithPerceptionTracking {
        core
        .alert("新建文件夹", isPresented: $newFolder) {
            TextField("名称", text: $field)
            Button("取消", role: .cancel) {}
            Button("新建") { store.addFolder(folder, field) }
        }
        .alert("重命名文件夹", isPresented: Binding(get: { renameFolder != nil }, set: { if !$0 { renameFolder = nil } })) {
            TextField("名称", text: $field)
            Button("取消", role: .cancel) { renameFolder = nil }
            Button("好") { if let f = renameFolder { store.renameFolder(f, field); sync() }; renameFolder = nil }
        }
        .confirmationDialog("删除文件夹「\(deleteFolder.map(NoteStore.leaf) ?? "")」？", isPresented: Binding(get: { deleteFolder != nil }, set: { if !$0 { deleteFolder = nil } }), titleVisibility: .visible) {
            Button("删除文件夹，笔记移到未分类") { if let f = deleteFolder { store.deleteFolder(f, deleteNotes: false); sync() }; deleteFolder = nil }
            Button("连里面的笔记一起删除", role: .destructive) { if let f = deleteFolder { store.deleteFolder(f, deleteNotes: true); sync() }; deleteFolder = nil }
        }
        .alert("重命名", isPresented: Binding(get: { rename != nil }, set: { if !$0 { rename = nil } })) {
            TextField("名称", text: $field)
            Button("取消", role: .cancel) { rename = nil }
            Button("好") { if let n = rename, !field.isEmpty { store.update(n.id) { $0.title = field } }; rename = nil; sync() }
        }
        .alert("移到文件夹", isPresented: Binding(get: { moving != nil }, set: { if !$0 { moving = nil } })) {
            TextField("文件夹路径，如 化学/UT3（留空 = 未分类）", text: $field)
            Button("取消", role: .cancel) { moving = nil }
            Button("好") {
                if let n = moving {
                    let f = field.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "/")
                    store.update(n.id) { $0.folder = f }
                    if !f.isEmpty && !store.folderList.contains(f) { store.folderList.append(f) }
                }
                moving = nil; sync()
            }
        } message: { Text(store.folders.isEmpty ? "输入新文件夹名称" : "已有：" + store.folders.joined(separator: "、")) }
        .alert("导入失败", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {} message: { Text(error ?? "") }
    
}}

    private func sync() { Task { await SyncManager.shared.sync() } }

    private func row(_ n: NoteDoc) -> some View {
        HStack(spacing: 12) {
            NoteThumb(id: n.id, page: n.pages.first).frame(width: 44, height: 58)
            VStack(alignment: .leading, spacing: 3) {
                Text(n.title).font(.headline)
                Text("\(n.pages.count) 页 · " + Date(timeIntervalSince1970: n.modified).formatted(date: .abbreviated, time: .shortened))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct NoteThumb: View {
    let id: String
    let page: NotePage?
    @State private var img: UIImage?
    var body: some View { WithPerceptionTracking {
        ZStack {
            Color.white
            if let img { Image(uiImage: img).resizable().scaledToFit() }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))
        .task(id: page) { if let page { img = NoteRender.flat(id, page, width: 160) } }
    
}}
}

struct NoteNewSheet: View {
    let done: (String?) -> Void
    @State private var title = "笔记 " + Date().formatted(date: .numeric, time: .omitted)
    @State private var style: NotePaper = .lined
    @State private var letter = false
    @State private var pages = 1
    var body: some View { WithPerceptionTracking {
        Form {
            Section {
                TextField("名称", text: $title)
                Picker("纸张", selection: $style) { ForEach(NotePaper.allCases) { Text($0.name).tag($0) } }
                Picker("尺寸", selection: $letter) { Text("A4").tag(false); Text("Letter").tag(true) }
                Stepper("页数：\(pages)", value: $pages, in: 1...50)
            }
            .listRowBackground(Color.cardBackground)
        }
        .appList()
        .navigationTitle("新建笔记").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消") { done(nil) } }
            ToolbarItem(placement: .confirmationAction) {
                Button("新建") {
                    let n = NoteStore.shared.createBlank(title: title.isEmpty ? "笔记" : title, style: style, size: letter ? [612, 792] : [595, 842], pages: pages)
                    done(n.id)
                }.bold()
            }
        }
    
}}
}

// MARK: - Document

enum NoteTool: String { case pen, select }

struct NoteDocView: View {
    let id: String
    @State private var store = NoteStore.shared
    @State private var zoom: CGFloat = 1
    @State private var jump: CGFloat?
    @State private var vctl = ViewCtl()
    @State private var current: String?
    @State private var selected: String?
    @State private var editing: NoteItem?
    @State private var showPages = false
    @State private var showQuiz = false
    @State private var showGen = false
    /// Last user scroll on this window. A plain reference (not @State) so scrolling doesn't re-render the whole note every frame.
    private final class Stamp { var t = Date.distantPast }
    @State private var mainUser = Stamp()
    @State private var newPaper: String?
    @AppStorage("notes.dsScope") private var scope = "all"
    @State private var ctx: DSContext?
    @State private var share: ShareItem?
    @State private var imgSource: ImportSource?
    @State private var imgPhotos: [Data] = []
    @State private var camera = false
    @State private var rename = false
    @State private var field = ""
    @AppStorage("notes.tools") private var showTools = true
    /// Notes through the shared PDF engine (default). The classic page view stays for editing text boxes/images.
    @AppStorage("notes.pdfView") private var usePDF = true
    @State private var classic = false
    /// The PDF view couldn't be built in time (or failed): this note opens in the classic page view instead.
    @State private var pdfFailed = false
    @State private var marginTick = 0
    /// 笔盘 shown = drawing; hidden = scroll / select.
    private var tool: NoteTool { showTools ? .pen : .select }

    private var doc: NoteDoc? { store.docs[id] }
    private var pageIndex: Int { doc?.pages.firstIndex { $0.id == current } ?? 0 }

    var body: some View { WithPerceptionTracking {
        HStack(spacing: 0) {
            if showPages && !Self.appSidebar {
                // Collapsible page sidebar (like Preview / GoodNotes): thumbnails, jump, reorder/add/delete, bookmarks.
                NotePagesSheet(id: id, current: $current, inline: true) { i in vctl.goPage?(i) }
                    .frame(width: 210)
                    .transition(.move(edge: .leading).combined(with: .opacity))
                Divider()
            }
            content
        }
        .onAppear { if Self.appSidebar { OpenNote.shared.id = id; OpenNote.shared.current = current; OpenNote.shared.go = { [vctl] i in vctl.goPage?(i) } } }
        .onDisappear { if Self.appSidebar, OpenNote.shared.id == id { OpenNote.shared.id = nil; OpenNote.shared.go = nil } }
        .cwOnChange(of: current) { _, c in if Self.appSidebar, OpenNote.shared.id == id { OpenNote.shared.current = c } }
    
}}

    /// Nodus on iPad: page thumbnails live in the app's own sidebar column.
    static var appSidebar: Bool { RootView.notesOnly && UIDevice.current.userInterfaceIdiom == .pad }

    @ViewBuilder private var content: some View {
        Group {
            if let doc, usePDF, !classic, !pdfFailed {
                NotePDFBody(id: id, drawing: tool == .pen, onFail: { pdfFailed = true }, marginTick: marginTick, onPage: { i in
                    if doc.pages.indices.contains(i), current != doc.pages[i].id { current = doc.pages[i].id }
                }, ctl: vctl)
            } else if let doc {
                VStack(spacing: 0) {
                    GeometryReader { geo in
                        let base = min(1000, max(200, geo.size.width - 32))
                        ZoomScroll(size: CGSize(width: base + 32, height: contentHeight(doc, base)), zoom: $zoom, jump: $jump,
                                   onScroll: { y in pageAt(doc, base, y) }, locked: vctl.locked, onUser: { top, z in
                                       // Big screen moved by the user: the pad follows (and stale pad positions are ignored for a moment).
                                       mainUser.t = Date()
                                       guard PadHub.shared.padOpen else { return }
                                       let f = base / NoteRender.logicalWidth
                                       var t = Self.pad
                                       for p in doc.pages {
                                           let h = blockH(p, base)
                                           if top < t + h + Self.gap {
                                               let r = CGRect(x: 0, y: max(0, top - t) / f, width: geo.size.width / z / f, height: geo.size.height / z / f)
                                               NotificationCenter.default.post(name: .mainViewport, object: "note:" + NoteStore.inkKey(id, p.id), userInfo: ["r": r])
                                               return
                                           }
                                           t += h + Self.gap
                                       }
                                   }) {
                            pagesStack(doc, base)
                        }
                        .overlay(alignment: .topTrailing) { ViewHUD(ctl: vctl) }
                        .onAppear {
                            vctl.goPage = { i in
                                guard let d = NoteStore.shared.docs[id], d.pages.indices.contains(i) else { return }
                                current = d.pages[i].id; jump = offset(d, base, d.pages[i].id)
                            }
                        }
                        .cwOnChange(of: base) { _, b in
                            vctl.goPage = { i in
                                guard let d = NoteStore.shared.docs[id], d.pages.indices.contains(i) else { return }
                                current = d.pages[i].id; jump = offset(d, b, d.pages[i].id)
                            }
                        }
                        .onReceive(NotificationCenter.default.publisher(for: .padViewport)) { n in
                            // 手写板 scrolled/zoomed: show the same part of the same page.
                            guard Date().timeIntervalSince(mainUser.t) > 0.6, PadHub.shared.mainFollows, let ch = n.object as? String, let r = n.userInfo?["r"] as? CGRect, r.width > 1,
                                  let pi = doc.pages.firstIndex(where: { "note:" + NoteStore.inkKey(id, $0.id) == ch }) else { return }
                            let f = base / NoteRender.logicalWidth
                            if PadHub.syncZoom && !vctl.locked {
                                let z = min(DisplayInfo.maxZoom, max(0.5, geo.size.width / (r.width * f + 32 * 0)))
                                if abs(z - zoom) > 0.01 { zoom = z }
                            }
                            var top = Self.pad
                            for q in doc.pages.prefix(pi) { top += blockH(q, base) + Self.gap }
                            let nj = top + r.minY * f
                            if abs(nj - (jump ?? -1000)) > 0.5 { jump = nj }
                            if current != doc.pages[pi].id { current = doc.pages[pi].id }
                        }
                        .onReceive(NotificationCenter.default.publisher(for: .padPage)) { n in
                            guard (n.object as? String) == "note-" + id, let i = n.userInfo?["i"] as? Int, doc.pages.indices.contains(i) else { return }
                            current = doc.pages[i].id; jump = offset(doc, base, doc.pages[i].id)
                        }
                    }
                }
            } else {
                ContentUnavailableView("找不到这份笔记", systemImage: "doc.questionmark")
            }
        }
        .appScreen()
        .navigationTitle(doc?.title ?? "")
        .onAppear { for p in doc?.pages ?? [] { let k = NoteStore.inkKey(id, p.id); InkBitmapCache.prewarm({ PDFInk.load(k, 0) }) } }
        .noteRecent(.note(id), doc?.title ?? "笔记", "笔记")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .deepSeek(ctx)
        .cwOnChange(of: zoom) { _, z in vctl.report(zoom: z) }
        .cwOnChange(of: pageIndex) { _, i in vctl.report(page: i, of: doc?.pages.count ?? 1) }
        .onAppear {
            vctl.setZoom = { z in zoom = z }
            vctl.thumb = { i in
                guard let d = NoteStore.shared.docs[id], d.pages.indices.contains(i) else { return nil }
                return NoteRender.background(id, d.pages[i], width: 180)
            }
            vctl.bind(key: "note-" + id)
            vctl.report(page: pageIndex, of: doc?.pages.count ?? 1)
            vctl.report(zoom: zoom)
            if current == nil { current = doc?.pages.first?.id }
            if let s = PadSources.note(id) { PadHub.shared.activate(s, index: pageIndex) }
        }
        .onDisappear { PadHub.shared.deactivate("note-" + id) }
        .onReceive(NotificationCenter.default.publisher(for: .padAddPage)) { n in
            guard (n.object as? String) == "note-" + id, let doc else { return }
            let last = doc.pages.last
            padAdd(after: last)
        }
        .cwOnChange(of: current) { _, _ in PadHub.shared.setIndex("note-" + id, pageIndex) }
        .cwOnChange(of: doc?.pages.count ?? 0) { _, _ in if let s = PadSources.note(id) { PadHub.shared.activate(s, index: pageIndex, force: true) } }
        .task(id: "\(scope)|\(current ?? "")|\(Int(doc?.modified ?? 0))") {
            try? await Task.sleep(nanoseconds: UInt64(600) * 1_000_000)
            if !Task.isCancelled { ctx = makeContext() }
        }
        .cwOnChange(of: showTools) { _, _ in selected = nil }
        .sheet(isPresented: $showQuiz) { WithPerceptionTracking { quizSheet(gen: false) 
}}
        .sheet(isPresented: $showGen) { WithPerceptionTracking { quizSheet(gen: true) 
}}
        .cwNavigationDestination(item: $newPaper) { nid in WithPerceptionTracking { ImportPaperView(id: nid) 
}}
        .sheet(item: $editing) { it in WithPerceptionTracking { CWNavigationStack { NoteTextEditor(docID: id, item: it) } 
}}
        .sheet(item: $share) { s in WithPerceptionTracking { RangeShareSheet(url: s.url, current: pageIndex) 
}}
        .sheet(isPresented: $camera) { WithPerceptionTracking { CameraPicker { im in camera = false; if let im { insert(im) } }.ignoresSafeArea() 
}}
        .importPickers(source: $imgSource, photos: $imgPhotos) { d, _ in
            guard let d else { return }
            for i in 0..<min(d.pageCount, 10) { if let im = ImpPDF.pageImage(d, i, width: 1600) { insert(im) } }
        }
        .alert("重命名", isPresented: $rename) {
            TextField("名称", text: $field)
            Button("取消", role: .cancel) {}
            Button("好") { if !field.isEmpty { store.update(id) { $0.title = field }; Task { await SyncManager.shared.sync() } } }
        }
    }

    // MARK: pages layout (unscaled points; ZoomScroll scales natively)

    private static let gap: CGFloat = 18, caption: CGFloat = 0, pad: CGFloat = 12
    private func blockH(_ p: NotePage, _ base: CGFloat) -> CGFloat { base * CGFloat(p.aspect) + Self.caption }
    private func contentHeight(_ doc: NoteDoc, _ base: CGFloat) -> CGFloat {
        var h = Self.pad * 2
        for (i, p) in doc.pages.enumerated() { h += blockH(p, base) + (i > 0 ? Self.gap : 0) }
        return h
    }
    private func offset(_ doc: NoteDoc, _ base: CGFloat, _ pid: String) -> CGFloat {
        var y = Self.pad
        for p in doc.pages { if p.id == pid { return max(0, y - 8) }; y += blockH(p, base) + Self.gap }
        return 0
    }
    private func pageAt(_ doc: NoteDoc, _ base: CGFloat, _ y: CGFloat) {
        var top = Self.pad
        for p in doc.pages {
            let end = top + blockH(p, base) + Self.gap
            if y < end { if current != p.id { current = p.id }; return }
            top = end
        }
    }
    private func pagesStack(_ doc: NoteDoc, _ base: CGFloat) -> some View {
        let ci = doc.pages.firstIndex { $0.id == current } ?? 0
        return VStack(spacing: Self.gap) {
            // Only pages near the viewport get a live page (background render + PencilKit canvas + items);
            // the rest are plain paper-coloured placeholders. Opening a 100-page PDF used to build all of them.
            let r = 1 + Int(ceil(1 / max(0.25, zoom)))
            ForEach(Array(doc.pages.enumerated()), id: \.element.id) { i, p in WithPerceptionTracking {
                if abs(i - ci) <= r {
                    NotePageView(docID: id, page: p, tool: tool, showTools: showTools, selected: $selected, editing: $editing, zoom: abs(i - ci) <= 1 ? zoom : 1)
                        .frame(width: base, height: base * CGFloat(p.aspect))
                } else {
                    NotePagePlaceholder(docID: id, page: p)
                        .frame(width: base, height: base * CGFloat(p.aspect))
                }
            
}}
        }
        .padding(.horizontal, 16).padding(.vertical, Self.pad)
        .frame(width: base + 32, alignment: .top)
    }
    @ViewBuilder private var zoomBadge: some View {
        if abs(zoom - 1) > 0.01 {
            Button { zoom = 1 } label: { Text("\(Int(zoom * 100))%").font(.caption.monospacedDigit()) }
                .glassButton().padding(12)
        }
    }

    // MARK: DeepSeek context

    @AppStorage("notes.dsRange") private var dsRange = ""
    @ViewBuilder private func quizSheet(gen: Bool) -> some View {
        if gen {
            if let doc {
                CWNavigationStack {
                    PDFGenSheet(title: doc.title, subject: "笔记", pageCount: doc.pages.count,
                                 page: { i in
                                     guard doc.pages.indices.contains(i) else { return (nil, "") }
                                     let p = doc.pages[i]
                                     let t = p.items.compactMap { $0.kind == "text" ? $0.text : nil }.joined(separator: "\n")
                                     return (NoteRender.background(id, p, width: 1400), t)
                                 },
                                 pdf: { (FileManager.default.fileExists(atPath: NoteDisplay.url(doc).path) ? PDFDocument(url: NoteDisplay.url(doc)) : nil) ?? ImpPDF.from(images: doc.pages.map { NoteRender.background(id, $0, width: 1400) }) },
                                 startPage: pageIndex, onDone: { nid in DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { newPaper = nid } })
                }
            }
                } else {
            if let doc {
                CWNavigationStack {
                    PDFQuizSheet(title: doc.title, subject: "笔记", pageCount: doc.pages.count,
                                 page: { i in
                                     guard doc.pages.indices.contains(i) else { return (nil, "") }
                                     let p = doc.pages[i]
                                     let t = p.items.compactMap { $0.kind == "text" ? $0.text : nil }.joined(separator: "\n")
                                     return (NoteRender.background(id, p, width: 1400), t)
                                 },
                                 pdf: { (FileManager.default.fileExists(atPath: NoteDisplay.url(doc).path) ? PDFDocument(url: NoteDisplay.url(doc)) : nil) ?? ImpPDF.from(images: doc.pages.map { NoteRender.background(id, $0, width: 1400) }) },
                                 startPage: pageIndex, onDone: { nid in DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { newPaper = nid } })
                }
            }
                }
    }
    private func padAdd(after last: NotePage?) {
        var style = "lined"
        if let l = last, l.src == nil { style = l.style }
        let size: [Double] = last?.size ?? [595, 842]
        let p = NotePage(style: style, size: size)
        store.update(id) { $0.pages.append(p) }
        current = p.id
    }
    private func setMargin(l: CGFloat, r: CGFloat) {
        InkSafety.flushAll()
        NoteMargins.set(id, l: l, r: r)
        // Margins show in the PDF view: switch to it if the note is in the text-box editing view.
        if classic { classic = false }; if !usePDF { usePDF = true }
        marginTick += 1
    }
    /// 全文 / 本页 / 特定范围 (e.g. "3-12", "3–12", "5"): page indices sent to DeepSeek.
    private func scopeIndices(_ doc: NoteDoc) -> [Int] {
        switch scope {
        case "page": return doc.pages.indices.contains(pageIndex) ? [pageIndex] : []
        case "range":
            let r = DSRange.parse(dsRange, count: doc.pages.count)
            return r.isEmpty ? Array(doc.pages.indices) : r
        default: return Array(doc.pages.indices)
        }
    }
    private func scopeLabel(_ doc: NoteDoc) -> String {
        switch scope {
        case "page": return "第 \(pageIndex + 1) 页"
        case "range":
            let r = DSRange.parse(dsRange, count: doc.pages.count)
            return r.isEmpty ? "全文 \(doc.pages.count) 页（范围无效）" : "第 \(r.first! + 1)–\(r.last! + 1) 页"
        default: return "全文 \(doc.pages.count) 页"
        }
    }
    private var attachedPages: [NotePage] {
        guard let doc else { return [] }
        if scope == "page" { return doc.pages.indices.contains(pageIndex) ? [doc.pages[pageIndex]] : [] }
        // Annotated pages, current page first, at most 4.
        var ps = doc.pages.filter { NoteRender.annotated($0, id) }
        if let c = ps.firstIndex(where: { $0.id == current }) { ps.insert(ps.remove(at: c), at: 0) }
        return Array(ps.prefix(4))
    }

    @ViewBuilder private func contextBar(_ doc: NoteDoc) -> some View {
        let n = attachedPages.count
        let pages = scopeLabel(doc)
        HStack(spacing: 10) {
            Image(systemName: "sparkles").foregroundStyle(.secondary)
            Text("DeepSeek 会看到：\(pages)文字" + (n > 0 ? " + \(n) 张页面图" : "")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 4)
            if scope == "range" {
                DSRangeWheels(range: $dsRange, count: doc.pages.count)
            }
            Picker("", selection: $scope) { Text("全文").tag("all"); Text("本页").tag("page"); Text("范围").tag("range") }
                .pickerStyle(.segmented).frame(width: 180).controlSize(.small)
        }
        .padding(.horizontal, 16).padding(.vertical, 6)
    }

    private func makeContext() -> DSContext? {
        guard let doc else { return nil }
        var text = ""
        let list: [(Int, NotePage)] = scopeIndices(doc).map { ($0, doc.pages[$0]) }
        for (i, p) in list {
            let t = NoteRender.pageText(id, p)
            if !t.isEmpty { text += "【第 \(i + 1) 页】\n" + t + "\n\n" }
        }
        if text.isEmpty { text = "（这份笔记没有文字层或文本框，内容见附图。）" }
        let imgs = attachedPages.map { NoteRender.flat(id, $0, width: 1000) }
        let pages = scopeLabel(doc)
        let note = "会看到：" + pages + "文字" + (imgs.isEmpty ? "" : " + \(imgs.count) 张页面图")
        // No app-side cap: the whole chosen text is sent (DeepSeek reports if it's over the model's context).
        var c = DSContext(key: "note-" + id + (scope == "page" ? "-" + (current ?? "") : scope == "range" ? "-r" + dsRange : ""), subject: "笔记", title: doc.title + (scope == "all" ? "" : " · " + pages),
                         page: text, images: imgs)
        c.scopeNote = note
        c.doc = "note-" + id
        return c
    }

    // MARK: actions

    private func insert(_ im: UIImage) {
        guard let doc, doc.pages.indices.contains(pageIndex), let f = store.addImage(id, im) else { return }
        let w = 0.5, h = w * Double(im.size.height / max(1, im.size.width))
        let p = doc.pages[pageIndex]
        let item = NoteItem(kind: "image", x: 0.25, y: min(0.2, max(0, p.aspect - h)), w: w, h: h, file: f)
        store.update(id) { $0.pages[pageIndex].items.append(item) }
        showTools = false; selected = item.id
    }
    private func addText() {
        guard let doc, doc.pages.indices.contains(pageIndex) else { return }
        let item = NoteItem(kind: "text", x: 0.1, y: 0.15, w: 0.6, h: 0.15, text: "")
        store.update(id) { $0.pages[pageIndex].items.append(item) }
        showTools = false; selected = item.id; editing = item
    }
    private func addPage(style: String? = nil) {
        guard let doc else { return }
        let base = doc.pages.indices.contains(pageIndex) ? doc.pages[pageIndex] : nil
        let p = NotePage(style: style ?? (base?.src == nil ? base?.style ?? "lined" : "lined"), size: base?.size ?? [595, 842])
        store.update(id) { $0.pages.insert(p, at: min(pageIndex + 1, $0.pages.count)) }
        current = p.id
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            PadButton()
            Button { showTools.toggle() } label: {
                Label(showTools ? "隐藏笔盘" : "笔盘", systemImage: showTools ? "pencil.tip.crop.circle.fill" : "pencil.tip.crop.circle")
            }
            Menu {
                Button { addText() } label: { Label("文本框", systemImage: "textformat") }
                Button { imgSource = .photos } label: { Label("照片", systemImage: "photo") }
                Button { imgSource = .files } label: { Label("文件里的图片 / PDF", systemImage: "folder") }
                if UIImagePickerController.isSourceTypeAvailable(.camera) { Button { camera = true } label: { Label("拍照", systemImage: "camera") } }
                Divider()
                Menu {
                    ForEach(NotePaper.allCases) { s in Button(s.name) { addPage(style: s.rawValue) } }
                } label: { Label("在后面加一页", systemImage: "plus.rectangle.on.rectangle") }
                if !pdfFailed {
                    // Blank writable paper beside every page (display only: the note's files and ink coordinates stay as they are).
                    Menu {
                        let m = NoteMargins.get(id)
                        Section("左边") { ForEach(NoteMargins.steps, id: \.self) { v in WithPerceptionTracking { Button { setMargin(l: v, r: m.r) } label: { Label(v == 0 ? "无" : "\(Int(v / 10))%", systemImage: abs(m.l - v) < 0.5 ? "checkmark" : "") } 
}} }
                        Section("右边") { ForEach(NoteMargins.steps, id: \.self) { v in WithPerceptionTracking { Button { setMargin(l: m.l, r: v) } label: { Label(v == 0 ? "无" : "\(Int(v / 10))%", systemImage: abs(m.r - v) < 0.5 ? "checkmark" : "") } 
}} }
                    } label: { Label("页边距", systemImage: "arrow.left.and.right.square") }
                }
            } label: { Image(systemName: "plus.circle") }
            Menu {
                Button { InkSafety.flushAll(); showQuiz = true } label: { Label("把 PDF 题目转成可作答", systemImage: "arrow.triangle.2.circlepath.doc.on.clipboard") }
                Button { InkSafety.flushAll(); showGen = true } label: { Label("根据此 PDF 出题", systemImage: "sparkles") }
            } label: { Image(systemName: "sparkles.rectangle.stack") }.accessibilityLabel("题目")
            if let doc, doc.pages.indices.contains(pageIndex) {
                let pid = doc.pages[pageIndex].id, on = doc.marks?[pid] != nil
                Button {
                    store.update(id) { d in var m = d.marks ?? [:]; if m[pid] != nil { m[pid] = nil } else { m[pid] = "" }; d.marks = m.isEmpty ? nil : m }
                } label: { Image(systemName: on ? "bookmark.fill" : "bookmark") }
                .tint(on ? .orange : nil).foregroundStyle(on ? Color.orange : Color.primary)
                .accessibilityLabel(on ? "取消书签" : "添加书签")
            }
            Button {
                let i = pageIndex
                if Self.appSidebar { OpenNote.shared.sidebarToggle += 1 }
                else { withAnimation(.spring(response: 0.35, dampingFraction: 0.86)) { showPages.toggle() } }
                // Keep the current page in view after the width changes.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { vctl.goPage?(i) }
            } label: { Image(systemName: showPages ? "sidebar.left" : "sidebar.squares.left") }.accessibilityLabel("页面")
            Menu {
                Button { field = doc?.title ?? ""; rename = true } label: { Label("重命名", systemImage: "pencil") }
                if usePDF {
                    Button { InkSafety.flushAll(); classic.toggle() } label: {
                        Label(classic ? "完成编辑（回到 PDF 视图）" : "编辑文本框和图片", systemImage: classic ? "checkmark.circle" : "character.textbox")
                    }
                }
                Section("导出") {
                    Button { let job = NoteExport.flattenedJob(id); Task { share = await Exporter.run(job).map { ShareItem(url: $0) } } } label: { Label("PDF（含手写、图片和文本框）", systemImage: "doc.richtext") }
                    Button { let job = NoteExport.originalJob(id); Task { share = await Exporter.run(job).map { ShareItem(url: $0) } } } label: { Label("原始 PDF", systemImage: "doc") }
                    Button { share = NoteExport.bundle(id).map { ShareItem(url: $0) } } label: { Label("完整导出包（可再导入）", systemImage: "shippingbox") }
                }
            } label: { Image(systemName: "ellipsis.circle") }
        }
    }
}

// MARK: - One page

struct NotePageView: View {
    let docID: String
    let page: NotePage
    let tool: NoteTool
    let showTools: Bool
    @Binding var selected: String?
    @Binding var editing: NoteItem?
    var zoom: CGFloat = 1
    @State private var bg: UIImage?
    /// Background pixels = view width × screen scale × zoom (re-rendered in steps so zooming stays sharp).
    private func bgWidth(_ W: CGFloat) -> CGFloat {
        let z = max(1, pow(2, ceil(log2(max(1, zoom)))))
        return min(4000, W * DisplayInfo.mainScale * z)
    }

    var body: some View { WithPerceptionTracking {
        GeometryReader { g in WithPerceptionTracking {
            let W = g.size.width
            ZStack(alignment: .topLeading) {
                if let bg { Image(uiImage: bg).resizable() } else { Color.white }
                ForEach(page.items) { it in WithPerceptionTracking {
                    NoteItemView(docID: docID, pageID: page.id, item: it, W: W, active: tool == .select, selected: $selected, editing: $editing)
                
}}
                NoteCanvas(key: NoteStore.inkKey(docID, page.id), title: NoteStore.shared.docs[docID]?.title ?? "", enabled: tool == .pen, tools: showTools)
                    .id(Int(W))
                    .allowsHitTesting(tool == .pen)
            }
            .onTapGesture { if tool == .select { selected = nil } }
            .task(id: "\(Int(W))|\(Int(bgWidth(W)))") {
                guard W > 10 else { return }
                if let c = NoteRender.cachedOnly(docID, page, width: bgWidth(W)) { bg = c; return }
                if bg == nil { bg = NoteRender.cachedOnly(docID, page, width: 300) }
                let im = await NoteRender.renderOffMain(docID, page, width: bgWidth(W))
                if !Task.isCancelled { bg = im }
            }
        
}}
        .aspectRatio(CGFloat(1 / page.aspect), contentMode: .fit)
        .clipShape(Rectangle())
        .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
    
}}
}

/// A far page: white paper (and its small thumbnail if one is cached), no canvas, no full render.
struct NotePagePlaceholder: View {
    let docID: String
    let page: NotePage
    var body: some View { WithPerceptionTracking {
        ZStack {
            Color.white
            if let t = NoteRender.cachedOnly(docID, page, width: 300) { Image(uiImage: t).resizable() }
        }
        .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
    
}}
}

struct NoteItemView: View {
    let docID: String
    let pageID: String
    let item: NoteItem
    let W: CGFloat
    let active: Bool
    @Binding var selected: String?
    @Binding var editing: NoteItem?
    @State private var drag: CGSize = .zero
    @State private var grow: CGSize = .zero

    private var isSel: Bool { active && selected == item.id }

    var body: some View { WithPerceptionTracking {
        let w = max(30, item.w * W + grow.width), h = max(24, item.h * W + grow.height)
        content
            .frame(width: w, height: h, alignment: .topLeading)
            .clipped()
            .overlay { if isSel { Rectangle().stroke(Color.accentColor, lineWidth: 2) } }
            .overlay(alignment: .bottomTrailing) {
                if isSel {
                    Circle().fill(Color.accentColor).frame(width: 22, height: 22).offset(x: 11, y: 11)
                        .gesture(DragGesture().onChanged { v in
                            if item.kind == "image" { let r = item.h / max(0.001, item.w); grow = CGSize(width: v.translation.width, height: v.translation.width * r) }
                            else { grow = v.translation }
                        }.onEnded { _ in commit { $0.w = Double(w / W); $0.h = Double(h / W) }; grow = .zero })
                }
            }
            .overlay(alignment: .topTrailing) {
                if isSel {
                    HStack(spacing: 6) {
                        if item.kind == "text" { Button { editing = item } label: { Image(systemName: "pencil") } }
                        Button(role: .destructive) { delete() } label: { Image(systemName: "trash") }
                    }
                    .font(.callout).padding(6).glassBackground(Capsule()).offset(y: -36)
                }
            }
            .offset(x: item.x * W + drag.width, y: item.y * W + drag.height)
            .gesture(active ? DragGesture(minimumDistance: 4).onChanged { v in selected = item.id; drag = v.translation }
                .onEnded { v in
                    commit { $0.x = max(-0.2, min(0.95, $0.x + Double(v.translation.width / W))); $0.y = max(-0.2, $0.y + Double(v.translation.height / W)) }
                    drag = .zero
                } : nil)
            .onTapGesture(count: 2) { if active && item.kind == "text" { editing = item } }
            .onTapGesture { if active { selected = item.id } }
            .allowsHitTesting(active)
    
}}

    @ViewBuilder private var content: some View {
        if item.kind == "image" {
            if let im = NoteStore.shared.image(docID, item.file) { Image(uiImage: im).resizable() } else { Color.gray.opacity(0.2) }
        } else {
            let t = item.text ?? ""
            Group {
                if t.isEmpty { Text("文本框").foregroundStyle(.secondary).font(.system(size: max(9, W / 42))) }
                else { MathText(text: t, size: max(9, W / 42), color: .black) }
            }
            .padding(4)
            .background(Color.white.opacity(isSel ? 0.9 : 0.001))
        }
    }

    private func commit(_ f: (inout NoteItem) -> Void) {
        NoteStore.shared.update(docID) { d in
            guard let p = d.pages.firstIndex(where: { $0.id == pageID }), let i = d.pages[p].items.firstIndex(where: { $0.id == item.id }) else { return }
            f(&d.pages[p].items[i])
        }
    }
    private func delete() {
        NoteStore.shared.update(docID) { d in
            guard let p = d.pages.firstIndex(where: { $0.id == pageID }) else { return }
            d.pages[p].items.removeAll { $0.id == item.id }
        }
        selected = nil
    }
}

struct NoteTextEditor: View {
    let docID: String
    let item: NoteItem
    @State private var text = ""
    @Environment(\.dismiss) private var dismiss
    var body: some View { WithPerceptionTracking {
        VStack(spacing: 0) {
            TextEditor(text: $text)
                .font(.body.monospaced()).cwScrollContentBackgroundHidden()
                .padding(10).frame(minHeight: 160)
                .background(Color.secondary.opacity(0.08))
            Divider()
            ScrollView { MathText(text: text.isEmpty ? "预览：支持 **粗体**、列表和 $LaTeX$" : text, size: 17).padding() }
        }
        .navigationTitle("文本框").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") {
                    NoteStore.shared.update(docID) { d in
                        for p in d.pages.indices { if let i = d.pages[p].items.firstIndex(where: { $0.id == item.id }) { d.pages[p].items[i].text = text } }
                    }
                    dismiss()
                }.bold()
            }
        }
        .onAppear { text = item.text ?? "" }
    
}}
}

/// Ink for one note page, stored at a fixed logical width so it survives resizing.
struct NoteCanvas: UIViewRepresentable {
    let key: String
    let title: String
    let enabled: Bool
    let tools: Bool

    func makeCoordinator() -> Coord { Coord(self) }
    func makeUIView(context: Context) -> InkCanvas {
        let v = QuietCanvas()
        v.backgroundColor = .clear; v.isOpaque = false
        v.overrideUserInterfaceStyle = .light   // white paper: ink colours stay true in dark mode
        v.drawingPolicy = .default
        v.isScrollEnabled = false
        v.delegate = context.coordinator
        context.coordinator.canvas = v
        let picker = CanvasRep.sharedPicker
        picker.addObserver(v)
        v.tool = picker.selectedTool
        context.coordinator.picker = picker
        DispatchQueue.main.async { context.coordinator.load() }
        let link = PadLink("note:" + key, canvas: v)
        link.host = { [weak v] in v?.inkView.layer }
        link.k = { [weak v] in (v?.bounds.width ?? NoteRender.logicalWidth) / NoteRender.logicalWidth }
        context.coordinator.link = link
        // 笔盘 on at open: show it without waiting for a first stroke.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak v, weak c = context.coordinator] in
            guard let v, let c, v.window != nil, c.parent.enabled, c.parent.tools else { return }
            if !NoteCanvas.anyActive { c.picker?.setVisible(true, forFirstResponder: v); v.becomeFirstResponder(); c.lastTouched = true }
        }
        return v
    }
    /// True when some note canvas already owns the 笔盘.
    static var anyActive: Bool {
        guard let w = PadHub.mainWindow else { return false }
        func find(_ v: UIView) -> Bool { (v is InkCanvas && v.isFirstResponder) || v.subviews.contains(where: find) }
        return find(w)
    }
    func updateUIView(_ v: InkCanvas, context: Context) {
        if context.coordinator.parent.key != key { context.coordinator.save(); context.coordinator.loadedWidth = 0 }
        context.coordinator.parent = self
        v.isUserInteractionEnabled = enabled
        if v.bounds.width > 10 && context.coordinator.loadedWidth != v.bounds.width { context.coordinator.load() }
        if v.window != nil {
            if enabled && tools { context.coordinator.picker?.colorUserInterfaceStyle = .light; context.coordinator.picker?.overrideUserInterfaceStyle = .light }
            context.coordinator.picker?.setVisible(enabled && tools, forFirstResponder: v)
            if !enabled && v.isFirstResponder { v.resignFirstResponder() }
        }
    }
    static func dismantleUIView(_ v: InkCanvas, coordinator: Coord) {
        coordinator.link?.tearDown(); coordinator.link = nil
        coordinator.save()
        coordinator.picker?.removeObserver(v)
        coordinator.picker?.colorUserInterfaceStyle = .unspecified
        coordinator.picker?.overrideUserInterfaceStyle = .unspecified
    }

    final class Coord: NSObject, InkCanvasDelegate {
        var parent: NoteCanvas
        weak var canvas: InkCanvas?
        var picker: InkToolPicker?
        var loadedWidth: CGFloat = 0
        var loading = false
        private var pending: DispatchWorkItem?
        init(_ p: NoteCanvas) {
            parent = p
            super.init()
            NotificationCenter.default.addObserver(forName: .noteInkFlush, object: nil, queue: .main) { [weak self] _ in self?.save() }
            PickerRestore.observe(self) { [weak self] in
                guard let self, self.parent.enabled, self.parent.tools, let v = self.canvas, v.window != nil, self.lastTouched, !DSInput.holding else { return }
                self.picker?.setVisible(true, forFirstResponder: v); v.becomeFirstResponder()
            }
        }
        var lastTouched = false
        var link: PadLink?

        func load() {
            guard let v = canvas, v.bounds.width > 10 else { return }
            if dirty { save() }   // never reload over strokes still waiting on the debounce
            loading = true
            loadedWidth = v.bounds.width
            let k = v.bounds.width / NoteRender.logicalWidth
            v.drawing = (PDFInk.load(parent.key, 0) ?? InkDrawing()).transformed(using: CGAffineTransform(scaleX: k, y: k))
            savedKey = parent.key
            loading = false
        }
        var dirty = false
        func save() {
            pending?.cancel(); pending = nil
            guard let v = canvas, loadedWidth > 10, dirty, savedKey == parent.key else { return }   // only pages actually written on
            dirty = false
            let k = NoteRender.logicalWidth / loadedWidth
            PDFInk.saveAsync(parent.key, 0, v.drawing.transformed(using: CGAffineTransform(scaleX: k, y: k)), title: parent.title, width: NoteRender.logicalWidth, erased: true)
        }
        /// Key the canvas content belongs to (a reused canvas must not save page A's ink as page B).
        var savedKey = ""
        func canvasViewDrawingDidChange(_ v: InkCanvas) {
            guard !loading else { return }
            dirty = true
            link?.changed(v.drawing)
            pending?.cancel()
            let w = DispatchWorkItem { [weak self] in self?.save() }
            pending = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: w)
        }
        func canvasViewDidBeginUsingTool(_ v: InkCanvas) {
            lastTouched = true
            if parent.tools && !DSInput.holding { picker?.setVisible(true, forFirstResponder: v); v.becomeFirstResponder() }
        }
    }
}

struct CameraPicker: UIViewControllerRepresentable {
    let done: (UIImage?) -> Void
    func makeCoordinator() -> Coord { Coord(done) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let v = UIImagePickerController(); v.sourceType = .camera; v.delegate = context.coordinator; return v
    }
    func updateUIViewController(_ v: UIImagePickerController, context: Context) {}
    final class Coord: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let done: (UIImage?) -> Void
        init(_ d: @escaping (UIImage?) -> Void) { done = d }
        func imagePickerController(_ p: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) { done(info[.originalImage] as? UIImage) }
        func imagePickerControllerDidCancel(_ p: UIImagePickerController) { done(nil) }
    }
}

// MARK: - Pages sheet (thumbnails, reorder, delete, add)

struct NotePagesSheet: View {
    let id: String
    @Binding var current: String?
    /// Sidebar in the note view (no sheet chrome; tapping jumps and stays open).
    var inline = false
    var onPick: ((Int) -> Void)? = nil
    @State private var store = NoteStore.shared
    @State private var confirm: String?
    @State private var onlyMarked = false
    @State private var renaming: String?
    @State private var markName = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View { WithPerceptionTracking {
        let all = store.docs[id]?.pages ?? []
        let marks = store.docs[id]?.marks ?? [:]
        let pages = all
        List {
            if !marks.isEmpty || onlyMarked {
                Picker("显示", selection: $onlyMarked) { Text("全部页面").tag(false); Text("只看书签").tag(true) }
                    .pickerStyle(.segmented).listRowBackground(Color.clear)
            }
            ForEach(Array(pages.enumerated()).filter { !onlyMarked || marks[$0.element.id] != nil }, id: \.element.id) { i, p in
                Button { current = p.id; if inline { onPick?(i) } else { dismiss() } } label: {
                  if inline {
                    VStack(spacing: 6) {
                        NoteThumb(id: id, page: p).frame(width: 130, height: 130 * p.aspect)
                            .overlay(RoundedRectangle(cornerRadius: 3).stroke(p.id == current ? Color.accentColor : Color.secondary.opacity(0.3), lineWidth: p.id == current ? 3 : 0.5))
                            .overlay(alignment: .topTrailing) { if marks[p.id] != nil { Image(systemName: "bookmark.fill").foregroundStyle(.orange).padding(4) } }
                        Text(marks[p.id].map { $0.isEmpty ? "\(i + 1)" : $0 } ?? "\(i + 1)").font(.caption).lineLimit(1)
                            .foregroundStyle(p.id == current ? Color.accentColor : .secondary)
                    }
                    .frame(maxWidth: .infinity)
                  } else {
                    HStack(spacing: 14) {
                        NoteThumb(id: id, page: p).frame(width: 70, height: 70 * p.aspect)
                        VStack(alignment: .leading) {
                            if let m = marks[p.id] {
                                Label(m.isEmpty ? "第 \(i + 1) 页" : m, systemImage: "bookmark.fill").font(.headline).labelStyle(.titleAndIcon)
                                    .foregroundStyle(.primary).tint(.orange)
                                Text("第 \(i + 1) 页").font(.caption).foregroundStyle(.secondary)
                            } else {
                                Text("第 \(i + 1) 页").font(.headline)
                                Text(p.src != nil ? "导入的页面" : (NotePaper(rawValue: p.style)?.name ?? "") + "纸").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if p.id == current { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                    }
                  }
                }
                .buttonStyle(.plain)
                .swipeActions { if pages.count > 1 { Button("删除", role: .destructive) { confirm = p.id } } }
                .contextMenu {
                    if marks[p.id] != nil {
                        Button { markName = marks[p.id] ?? ""; renaming = p.id } label: { Label("重命名书签", systemImage: "pencil") }
                        Button(role: .destructive) { setMark(p.id, nil) } label: { Label("取消书签", systemImage: "bookmark.slash") }
                    } else {
                        Button { setMark(p.id, "") } label: { Label("添加书签", systemImage: "bookmark") }
                    }
                }
            }
            .onMove { from, to in store.update(id) { $0.pages.move(fromOffsets: from, toOffset: to) } }
            .listRowBackground(Color.cardBackground)
            Section {
                Menu {
                    ForEach(NotePaper.allCases) { s in
                        Button(s.name) {
                            let p = NotePage(style: s.rawValue, size: pages.last?.size ?? [595, 842])
                            store.update(id) { $0.pages.append(p) }
                        }
                    }
                } label: { Label("在最后加一页", systemImage: "plus") }
            }
            .listRowBackground(Color.cardBackground)
        }
        .appList()
        .environment(\.editMode, .constant(.active))
        .alert("书签名称", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("名称", text: $markName)
            Button("取消", role: .cancel) {}
            Button("好") { if let r = renaming { setMark(r, markName.trimmingCharacters(in: .whitespaces)) } }
        }
        .confirmationDialog("删除这一页？上面的手写、图片和文本框也会删除。", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), titleVisibility: .visible) {
            Button("删除", role: .destructive) { if let c = confirm { store.deletePage(id, c); if current == c { current = nil } }; confirm = nil }
        }
    
}}
}

// MARK: - Export

enum NoteExport {
    private static func url(_ id: String, _ suffix: String, _ ext: String) -> URL {
        let n = (NoteStore.shared.docs[id]?.title ?? "note").replacingOccurrences(of: "/", with: "-")
        return ImpExport.out.appendingPathComponent(n + suffix + "." + ext)
    }
    /// Export work prepared on main (snapshot of the note + its images), run off main by Exporter, page by page.
    static func job(_ id: String, overlay: Bool, to u: URL) -> () -> URL? {
        InkSafety.flushAll()
        guard let d = NoteStore.shared.docs[id] else { return { nil } }
        var ims: [String: UIImage] = [:]
        if overlay { for p in d.pages { for it in p.items where it.kind == "image" { if let f = it.file, let im = NoteStore.shared.image(id, f) { ims[f] = im } } } }
        let baseURL = NoteStore.baseURL(id), hasBase = d.hasBase
        return {
            PDFInk.saveQ.sync {}   // pending ink writes are on disk
            let base = hasBase ? PDFDocument(url: baseURL) : nil   // own copy, only used on this thread
            let r = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 595, height: 842))
            do {
                try r.writePDF(to: u) { ctx in
                    for (i, p) in d.pages.enumerated() {
                        autoreleasepool {
                            ExportProgress.report(i, d.pages.count)
                            let rect = CGRect(x: 0, y: 0, width: p.size[0], height: p.size[1])
                            ctx.beginPage(withBounds: rect, pageInfo: [:])
                            let cg = ctx.cgContext
                            if let s = p.src, let pg = base?.page(at: s) {
                                let b = pg.bounds(for: .mediaBox)
                                cg.saveGState(); cg.translateBy(x: 0, y: rect.height); cg.scaleBy(x: rect.width / max(1, b.width), y: -rect.height / max(1, b.height))
                                pg.draw(with: .mediaBox, to: cg); cg.restoreGState()
                            } else {
                                NoteRender.drawPaper(p.style, in: rect, cg)
                            }
                            if overlay {
                                let W = rect.width
                                for it in p.items {
                                    let f = CGRect(x: it.x * W, y: it.y * W, width: it.w * W, height: it.h * W)
                                    if it.kind == "image", let fl = it.file, let im = ims[fl] { im.draw(in: f) }
                                    else if it.kind == "text", let t = it.text { NoteRender.textImage(t, width: W, height: f.height).draw(with: f, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil) }
                                }
                                ImpExport.drawInk(NoteStore.inkKey(id, p.id), 0, in: rect)
                            }
                        }
                    }
                }
            } catch { return nil }
            return u
        }
    }
    static func flattenedJob(_ id: String) -> () -> URL? { job(id, overlay: true, to: url(id, "", "pdf")) }
    static func originalJob(_ id: String) -> () -> URL? {
        guard let d = NoteStore.shared.docs[id] else { return { nil } }
        if d.hasBase {
            let u = url(id, "（原始）", "pdf"), src = NoteStore.baseURL(id)
            return { try? FileManager.default.removeItem(at: u); try? FileManager.default.copyItem(at: src, to: u); return u }
        }
        return job(id, overlay: false, to: url(id, "（原始）", "pdf"))
    }
    private static func render(_ id: String, overlay: Bool, to u: URL) -> URL? {
        InkSafety.flushAll()   // save ink still waiting on the debounce
        guard let d = NoteStore.shared.docs[id] else { return nil }
        let r = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 595, height: 842))
        do {
            try r.writePDF(to: u) { ctx in
                for p in d.pages {
                    let rect = CGRect(x: 0, y: 0, width: p.size[0], height: p.size[1])
                    ctx.beginPage(withBounds: rect, pageInfo: [:])
                    let cg = ctx.cgContext
                    if let s = p.src, let pg = NoteStore.shared.base(id)?.page(at: s) {
                        let b = pg.bounds(for: .mediaBox)
                        cg.saveGState(); cg.translateBy(x: 0, y: rect.height); cg.scaleBy(x: rect.width / max(1, b.width), y: -rect.height / max(1, b.height))
                        pg.draw(with: .mediaBox, to: cg); cg.restoreGState()
                    } else {
                        NoteRender.drawPaper(p.style, in: rect, cg)
                    }
                    if overlay { NoteRender.overlay(id, p, in: rect) }
                }
            }
        } catch { return nil }
        return u
    }
    static func flattened(_ id: String) -> URL? { render(id, overlay: true, to: url(id, "", "pdf")) }
    static func original(_ id: String) -> URL? {
        guard let d = NoteStore.shared.docs[id] else { return nil }
        if d.hasBase {
            let u = url(id, "（原始）", "pdf")
            try? FileManager.default.removeItem(at: u)
            try? FileManager.default.copyItem(at: NoteStore.baseURL(id), to: u)
            return u
        }
        return render(id, overlay: false, to: url(id, "（原始）", "pdf"))
    }
    static func bundle(_ id: String) -> URL? {
        guard let d = NoteBundle.make(id) else { return nil }
        let u = url(id, "", "prismpaper")
        try? d.write(to: u, options: .atomic)
        return u
    }
}

/// Full note export in the same `.prismpaper` file type (kind "note"); re-import from 笔记 or 导入的试卷 › 文件.
enum NoteBundle {
    struct B: Codable { var kind = "note"; var v = 1; var doc: NoteDoc; var base: Data?; var images: [String: Data]; var ink: [String: Data] }

    static func make(_ id: String) -> Data? {
        guard let d = NoteStore.shared.docs[id] else { return nil }
        var images: [String: Data] = [:], ink: [String: Data] = [:]
        for p in d.pages {
            for it in p.items { if let f = it.file, let x = try? Data(contentsOf: NoteStore.imgURL(id, f)) { images[f] = x } }
            if let x = try? Data(contentsOf: PDFInk.dir(NoteStore.inkKey(id, p.id)).appendingPathComponent("0.drawing")) { ink[p.id] = x }
        }
        return try? JSONEncoder().encode(B(doc: d, base: d.hasBase ? try? Data(contentsOf: NoteStore.baseURL(id)) : nil, images: images, ink: ink))
    }

    @discardableResult
    static func restore(_ data: Data) -> String? {
        guard var b = try? JSONDecoder().decode(B.self, from: data), b.kind == "note" else { return nil }
        if NoteStore.shared.docs[b.doc.id] != nil { b.doc.id = UUID().uuidString; b.doc.title += "（导入）" }
        let id = b.doc.id
        try? FileManager.default.createDirectory(at: NoteStore.dir(id).appendingPathComponent("img"), withIntermediateDirectories: true)
        if let x = b.base { try? x.write(to: NoteStore.baseURL(id)) }
        for (f, x) in b.images { try? x.write(to: NoteStore.imgURL(id, f)) }
        for (pid, x) in b.ink {
            let k = NoteStore.inkKey(id, pid)
            if let dr = try? InkDrawing(data: x) { PDFInk.save(k, 0, dr, title: b.doc.title, width: NoteRender.logicalWidth) }
        }
        NoteStore.shared.save(b.doc, touch: false)
        Task { await SyncManager.shared.sync() }
        return id
    }
}

// MARK: - Storage

struct NotesStorageSection: View {
    @State private var store = NoteStore.shared
    @State private var confirmAll = false
    var body: some View { WithPerceptionTracking {
        Section {
            if store.docs.isEmpty { Text("没有笔记").foregroundStyle(.secondary) }
            ForEach(store.sorted) { n in WithPerceptionTracking {
                LabeledContent(n.title, value: ByteCountFormatter.string(fromByteCount: Int64(store.size(n.id)), countStyle: .file))
                    .swipeActions { Button("删除", role: .destructive) { store.delete(n.id) } }
            
}}
            if !store.docs.isEmpty { Button("全部删除", role: .destructive) { confirmAll = true } }
        } header: { Text("笔记") } footer: { Text("笔记的页面、手写、图片和文本框只存在这台设备，不会自动删除。标题和文件夹会同步。") }
        .listRowBackground(Color.cardBackground)
        .confirmationDialog("删除所有笔记？", isPresented: $confirmAll, titleVisibility: .visible) {
            Button("全部删除", role: .destructive) { store.docs.keys.forEach { store.delete($0) } }
        }
    
}}
}

extension Notification.Name { static let noteInkFlush = Notification.Name("noteInkFlush") }

/// Writes every pending ink save now (app going to background, before heavy work).
enum InkSafety {
    static func flushAll() {
        let post = { NotificationCenter.default.post(name: .noteInkFlush, object: nil) }
        if Thread.isMainThread { post() } else { DispatchQueue.main.sync(execute: post) }
    }
}


// MARK: - Writable margins for notes (display only)

enum NoteMargins {
    /// Logical units (page width = 1000): 0, 10 %, 20 %, 30 %, 40 %, 60 % of the page width per side.
    static let steps: [CGFloat] = [0, 100, 200, 300, 400, 600]
    static func get(_ id: String) -> (l: CGFloat, r: CGFloat) {
        let a = UserDefaults.standard.array(forKey: "note.margins." + id) as? [Double] ?? []
        return a.count == 2 ? (CGFloat(a[0]), CGFloat(a[1])) : (0, 0)
    }
    static func set(_ id: String, l: CGFloat, r: CGFloat) { UserDefaults.standard.set([Double(l), Double(r)], forKey: "note.margins." + id) }
}

// MARK: - Notes through PDFKit

/// A note shown as one PDF: every page NoteRender.logicalWidth points wide (so ink coordinates match the stored
/// ones exactly), with the original PDF page (vector) or the paper style, plus images and text boxes drawn in.
/// Built off the main thread into Caches, keyed by the page content; the note's own files are never changed.
enum NoteDisplay {
    static let q = DispatchQueue(label: "note.display", qos: .userInitiated, attributes: .concurrent)   // one slow note never blocks the others
    static func signature(_ d: NoteDoc) -> String {
        var h = Hasher()
        for p in d.pages { h.combine(p) }
        let m = NoteMargins.get(d.id); h.combine(m.l); h.combine(m.r)
        return "\(d.id)-\(d.pages.count)-\(UInt(bitPattern: h.finalize()))"
    }
    static func url(_ d: NoteDoc) -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("note-display", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(signature(d) + ".pdf")
    }
    /// Main-thread PDFDocument for the note (built in the background if needed).
    @MainActor static func document(_ d: NoteDoc) async -> PDFDocument? {
        let u = url(d)
        if !FileManager.default.fileExists(atPath: u.path) {
            // images are loaded on main first (NoteStore isn't thread-safe), drawn off-main
            var ims: [String: UIImage] = [:]
            for p in d.pages { for it in p.items where it.kind == "image" { if let f = it.file, let im = NoteStore.shared.image(d.id, f) { ims[f] = im } } }
            let base = NoteStore.baseURL(d.id), hasBase = d.hasBase
            let mg = NoteMargins.get(d.id)
            let ok: Bool = await withCheckedContinuation { c in
                q.async {
                    let src = hasBase ? PDFDocument(url: base) : nil   // own copy: only used on this queue
                    let W = NoteRender.logicalWidth
                    let r = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: W, height: W * 1.414))
                    let data = r.pdfData { ctx in
                        for p in d.pages {
                            let rect = CGRect(x: 0, y: 0, width: W, height: W * CGFloat(p.aspect))
                            // Writable margins: a wider white page, the note's page drawn at x = left margin.
                            ctx.beginPage(withBounds: CGRect(x: 0, y: 0, width: W + mg.l + mg.r, height: rect.height), pageInfo: [:])
                            let cg = ctx.cgContext
                            if mg.l + mg.r > 0 {
                                UIColor.white.setFill(); cg.fill(CGRect(x: 0, y: 0, width: W + mg.l + mg.r, height: rect.height))
                                UIColor(white: 0.85, alpha: 1).setStroke(); cg.setLineWidth(1)
                                if mg.l > 0 { cg.stroke(CGRect(x: mg.l, y: 0, width: 0, height: rect.height)) }
                                if mg.r > 0 { cg.stroke(CGRect(x: mg.l + W, y: 0, width: 0, height: rect.height)) }
                                cg.translateBy(x: mg.l, y: 0)
                            }
                            if let s = p.src, let pg = src?.page(at: s) {
                                UIColor.white.setFill(); cg.fill(rect)
                                let b = pg.bounds(for: .mediaBox)
                                let k = W / max(1, b.width)
                                cg.saveGState(); cg.translateBy(x: 0, y: rect.height); cg.scaleBy(x: k, y: -k)
                                pg.draw(with: .mediaBox, to: cg); cg.restoreGState()
                            } else {
                                NoteRender.drawPaper(p.style, in: rect, cg)
                            }
                            for it in p.items {
                                let f = CGRect(x: it.x * W, y: it.y * W, width: it.w * W, height: it.h * W)
                                if it.kind == "image", let fl = it.file, let im = ims[fl] { im.draw(in: f) }
                                else if it.kind == "text", let t = it.text {
                                    NoteRender.textImage(t, width: W, height: f.height).draw(with: f, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
                                }
                            }
                        }
                    }
                    c.resume(returning: (try? data.write(to: u, options: .atomic)) != nil)
                }
            }
            guard ok else { return nil }
            prune(keep: u)
        }
        return PDFDocument(url: u)
    }
    /// Old builds of this note are removed (the signature changes on every page edit).
    static func prune(keep: URL) {
        let id = keep.lastPathComponent.components(separatedBy: "-").prefix(5).joined(separator: "-")
        let dir = keep.deletingLastPathComponent()
        for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] where f != keep && f.lastPathComponent.hasPrefix(id) {
            try? FileManager.default.removeItem(at: f)
        }
    }
}

/// The note's pages in a PDFView (same engine as imported papers): native scrolling/zoom, ink overlays only for
/// visible pages. Text boxes and images are drawn into the page; editing them uses the classic view.
struct NotePDFBody: View {
    let id: String
    var drawing = true
    var onFail: () -> Void = {}
    var marginTick = 0
    let onPage: (Int) -> Void
    let ctl: ViewCtl
    @State private var store = NoteStore.shared
    @State private var pdf: PDFDocument?
    @State private var builtFor = ""
    @State private var ink = InkProvider()
    var body: some View { WithPerceptionTracking {
        Group {
            if let pdf, let d = store.docs[id] {
                PDFKitView(doc: pdf, onPage: onPage, ink: ink, inkKey: "note-" + id, inkTitle: d.title, ctl: ctl,
                           noteID: id, noteKeys: d.pages.map { NoteStore.inkKey(id, $0.id) })
                    .ignoresSafeArea(edges: .bottom)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: (store.docs[id].map(NoteDisplay.signature) ?? "") + "|\(marginTick)") {
            guard let d = store.docs[id] else { return }
            let sig = NoteDisplay.signature(d)
            guard sig != builtFor else { return }
            if let p = await NoteDisplay.document(d) {
                // Save pending ink with the old margins before the new ones apply.
                ink.flushAll()
                let m = NoteMargins.get(d.id); ink.noteMargin = (m.l, m.r)
                pdf = p; builtFor = sig
            }
            else if pdf == nil { onFail() }
        }
        .task {
            // Never sit on the spinner: if the PDF isn't ready in 6 s, open the classic view (same files, nothing changes).
            try? await Task.sleep(nanoseconds: UInt64(6 * 1_000_000_000))
            if pdf == nil, !Task.isCancelled { onFail() }
        }
        .onAppear { ink.enabled = drawing }
        .cwOnChange(of: drawing) { _, v in ink.enabled = v }
        .onDisappear { ink.flushAll() }
    
}}
}


// MARK: - Files-style grid / list (笔记 and 最近使用)

/// The Files app's view-options button: 图标 / 列表, 排序方式, 使用分组.
struct FileViewOptions: View {
    @Binding var mode: String
    @Binding var sort: String
    @Binding var grouped: Bool
    var sorts: [(String, String)] = []
    var body: some View { WithPerceptionTracking {
        Menu {
            Picker("显示方式", selection: $mode.animation()) {
                Label("图标", systemImage: "square.grid.2x2").tag("grid")
                Label("列表", systemImage: "list.bullet").tag("list")
            }
            .pickerStyle(.inline)
            if !sorts.isEmpty {
                Picker(selection: $sort.animation()) {
                    ForEach(sorts, id: \.0) { k, t in Text(t).tag(k) }
                } label: { Label("排序方式", systemImage: "arrow.up.arrow.down") }
                .pickerStyle(.menu)
            }
            Toggle(isOn: $grouped.animation()) { Label("使用分组", systemImage: "rectangle.3.group") }
        } label: {
            Image(systemName: mode == "grid" ? "square.grid.2x2" : "list.bullet")
        }
        .accessibilityLabel("显示选项")
    
}}
    static func dateGroups<T>(_ xs: [T], _ time: (T) -> Double) -> [(String, [T])] {
        let cal = Calendar.current
        var b: [(String, [T])] = [("今天", []), ("昨天", []), ("过去 7 天", []), ("过去 30 天", []), ("更早", [])]
        for x in xs {
            let d = Date(timeIntervalSince1970: time(x))
            let days = cal.dateComponents([.day], from: cal.startOfDay(for: d), to: cal.startOfDay(for: Date())).day ?? 99
            let i = cal.isDateInToday(d) ? 0 : cal.isDateInYesterday(d) ? 1 : days < 7 ? 2 : days < 30 ? 3 : 4
            b[i].1.append(x)
        }
        return b.filter { !$0.1.isEmpty }
    }
}

/// One icon in the grid: thumbnail with a soft shadow, name (2 lines) and a small date line under it, like Files.
struct FileGridCell<Thumb: View>: View {
    let title: String
    let subtitle: String
    var selected: Bool? = nil
    @ViewBuilder let thumb: () -> Thumb
    var body: some View { WithPerceptionTracking {
        VStack(spacing: 6) {
            thumb()
                .frame(height: 170)
                .frame(maxWidth: .infinity)
                .overlay(alignment: .bottomTrailing) {
                    if let selected {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.title2).symbolRenderingMode(.palette)
                            .foregroundStyle(.white, selected ? Color.accentColor : Color.black.opacity(0.25))
                            .padding(6)
                    }
                }
            Text(title).font(.subheadline.weight(.medium)).multilineTextAlignment(.center).lineLimit(2).foregroundStyle(.primary)
            Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .contentShape(Rectangle())
    
}}
}

/// First page of a note (paper + ink + images), rendered once per change and cached.
struct NoteGridThumb: View {
    let doc: NoteDoc
    @State private var image: UIImage?
    private static let cache = NSCache<NSString, UIImage>()
    var body: some View { WithPerceptionTracking {
        let key = "\(doc.id)-\(Int(doc.modified))" as NSString
        Group {
            if let im = image ?? Self.cache.object(forKey: key) {
                Image(uiImage: im).resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(.black.opacity(0.12), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
            } else {
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.9))
                    .aspectRatio(0.707, contentMode: .fit)
                    .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
            }
        }
        .task(id: key) {
            if Self.cache.object(forKey: key) != nil { return }
            guard let p = doc.pages.first else { return }
            try? await Task.sleep(nanoseconds: UInt64(30) * 1_000_000)
            let im = NoteRender.flat(doc.id, p, width: 280)
            Self.cache.setObject(im, forKey: key); image = im
        }
    
}}
}


extension NotePagesSheet {
    /// nil removes the bookmark; "" = default name. Stored in the note itself (so it's in exports and Drive backups).
    func setMark(_ pid: String, _ name: String?) {
        NoteStore.shared.update(id) { d in var m = d.marks ?? [:]; m[pid] = name; d.marks = m.isEmpty ? nil : m }
    }
}

/// The note open in the main window (Nodus shows its pages in the app sidebar while it's open).
@MainActor @Perceptible final class OpenNote {
    static let shared = OpenNote()
    var id: String?
    var current: String?
    @PerceptionIgnored var go: ((Int) -> Void)?
    /// Toolbar "页面" button in Nodus toggles the app sidebar instead of a second one.
    var sidebarToggle = 0
}
