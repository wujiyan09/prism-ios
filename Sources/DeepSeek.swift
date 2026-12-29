import SwiftUI
import Security
import UIKit
import Observation

// MARK: - DeepSeek: key (Keychain, this device only), client (OpenAI-format chat/completions, SSE streaming)

enum DSKey {
    private static let service = "com.wujiyan09.prism.deepseek"
    private static let account = "api-key"
    private static var base: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }
    static func get() -> String? {
        var q = base
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data,
              let s = String(data: d, encoding: .utf8), !s.isEmpty else { return nil }
        return s
    }
    static func set(_ key: String?) {
        SecItemDelete(base as CFDictionary)
        guard let k = key?.trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty else { return }
        var q = base
        q[kSecValueData as String] = Data(k.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }
    static var has: Bool { DSKey.get() != nil }
}

enum DSModel: String, CaseIterable, Identifiable {
    case flash = "deepseek-flash"
    case pro = "deepseek-v4-pro"
    var id: String { rawValue }
    var vision: Bool { self == .flash }
    static var current: DSModel { DSModel(rawValue: UserDefaults.standard.string(forKey: "ds.model") ?? "") ?? .flash }
}

enum DSError: LocalizedError {
    case noKey, auth, balance, rate, server(Int, String), network(String), tooLong(Int)
    var errorDescription: String? {
        switch self {
        case .noKey: return "还没有填 DeepSeek API key。去 设置 → DeepSeek 填一下。"
        case .auth: return "API key 无效（401）。去 设置 → DeepSeek 检查一下。"
        case .balance: return "DeepSeek 账户余额不足（402）。去 platform.deepseek.com 充值后再试。"
        case .rate: return "请求太频繁（429），稍等一下再试。"
        case .server(let c, let m): return "DeepSeek 出错（\(c)）\(m.isEmpty ? "" : "：" + m)"
        case .network(let m): return "网络连接失败：\(m)"
        case .tooLong(let t): return "内容超出 DeepSeek 模型的上下文长度：这次大约 \(t / 1000)k tokens，超过了模型上限（约 128k）。换「本页」或「范围」少发几页再试。"
        }
    }
}

struct DSPart { var text: String; var images: [UIImage] = [] }

enum DSClient {
    static let endpoint = URL(string: "https://api.deepseek.com/chat/completions")!

    /// The prompt actually sent: the edited one from 设置 if set, else the built-in default.
    static var systemPrompt: String {
        let c = UserDefaults.standard.string(forKey: "ds.systemPrompt") ?? ""
        return c.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? defaultSystemPrompt : c
    }
    static let defaultSystemPrompt = """
    你是一位熟悉香港中学文凭试（HKDSE）的私人导师，学生是香港 S5 学生，科目包括 ICT、Mathematics（Core 与 M2）、Physics、Chemistry 和中文。
    规则：
    - 默认用简体中文回答；英文专业名词、课本术语、程序代码保留英文。学生用英文提问就用英文答。
    - 跟课本和 DSE 评分标准的方法走，不要用超纲方法；步骤清楚、简洁，不要客套话。
    - 所有数学内容一律用 LaTeX：行内用 $...$，独立一行用 $$...$$。哪怕只是一个变量、一个数字带单位、一个简单分数或次方都要包在 $ 里，例如写 $x^2+3x-4=0$、$\\frac{1}{2}$、$\\sqrt{3}$、$5\\,\\text{cm}$、$\\theta$；绝不能写成 x^2、sqrt(3)、1/2、√3、x² 这种纯文字或 Unicode 数学。不要用 \\( \\) 或 \\[ \\]。$...$ 里面绝对不要写中文（包括 \\text{中文}）：用字母代表事件或量，例如 $P(A\\mid B)$，再在正文里用中文说明 A、B 是什么。代码用 ``` 代码块。
    - 默认直接、清楚地回答：先给答案，再给关键步骤和理由。不要反问、不要只让学生自己想。
    - 只有当学生明确只要提示（例如按「给我提示（不给答案）」）时，才只给下一步的提示，不给答案或完整解法。
    - 如果没有给你答案或评分标准，不要假装知道官方答案。
    """

    private static func payload(_ msgs: [[String: Any]], model: DSModel, stream: Bool, json: Bool) -> Data {
        var body: [String: Any] = ["model": model.rawValue, "messages": msgs, "stream": stream]
        let think = UserDefaults.standard.bool(forKey: "ds.thinking")
        body["thinking"] = ["type": think ? "enabled" : "disabled"]
        if json { body["response_format"] = ["type": "json_object"] }
        return (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
    }

    static func message(_ role: String, _ p: DSPart, vision: Bool) -> [String: Any] {
        let imgs = vision ? p.images.compactMap { dataURL($0) } : []
        if imgs.isEmpty { return ["role": role, "content": p.text] }
        var c: [[String: Any]] = [["type": "text", "text": p.text]]
        for u in imgs { c.append(["type": "image_url", "image_url": ["url": u]]) }
        return ["role": role, "content": c]
    }

    static func dataURL(_ img: UIImage) -> String? {
        var im = img
        let maxSide: CGFloat = 1600
        let s = max(img.size.width, img.size.height)
        if s > maxSide {
            let k = maxSide / s
            let sz = CGSize(width: img.size.width * k, height: img.size.height * k)
            im = UIGraphicsImageRenderer(size: sz).image { _ in img.draw(in: CGRect(origin: .zero, size: sz)) }
        }
        // Flatten onto white so transparent ink/figures stay readable.
        let flat = UIGraphicsImageRenderer(size: im.size).image { ctx in
            UIColor.white.setFill(); ctx.fill(CGRect(origin: .zero, size: im.size)); im.draw(at: .zero)
        }
        guard let d = flat.jpegData(compressionQuality: 0.8) else { return nil }
        return "data:image/jpeg;base64," + d.base64EncodedString()
    }

    private static func request(_ body: Data) throws -> URLRequest {
        guard let key = DSKey.get() else { throw DSError.noKey }
        var r = URLRequest(url: endpoint)
        r.httpMethod = "POST"
        r.timeoutInterval = 180
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        r.httpBody = body
        lastEstimate = estimate(body)
        return r
    }

    /// Rough token count of the last request's text (Chinese ≈ 0.6 token/char, other text ≈ 0.3), for the length error.
    nonisolated(unsafe) static var lastEstimate = 0
    static func estimate(_ body: Data) -> Int {
        guard let o = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let ms = o["messages"] as? [[String: Any]] else { return 0 }
        var cjk = 0, other = 0
        func add(_ t: String) { for u in t.unicodeScalars { if (0x4E00...0x9FFF).contains(u.value) || (0x3400...0x4DBF).contains(u.value) { cjk += 1 } else { other += 1 } } }
        for m in ms {
            if let t = m["content"] as? String { add(t) }
            else if let parts = m["content"] as? [[String: Any]] { for p in parts { if let t = p["text"] as? String { add(t) } } }
        }
        return Int(Double(cjk) * 0.6 + Double(other) * 0.3)
    }
    private static func check(_ resp: URLResponse, _ body: String) throws {
        guard let h = resp as? HTTPURLResponse else { return }
        switch h.statusCode {
        case 200..<300: return
        case 401: throw DSError.auth
        case 402: throw DSError.balance
        case 429: throw DSError.rate
        default:
            var m = body
            if let d = body.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               let e = o["error"] as? [String: Any], let s = e["message"] as? String { m = s }
            let lm = m.lowercased()
            if h.statusCode == 413 || ((h.statusCode == 400 || h.statusCode == 422) && (lm.contains("context") || lm.contains("maximum") && lm.contains("token") || lm.contains("too long") || lm.contains("length"))) {
                throw DSError.tooLong(lastEstimate)
            }
            throw DSError.server(h.statusCode, String(m.prefix(200)))
        }
    }

    /// Streams the reply; `onDelta` gets each new piece of content on the main actor.
    static func stream(_ msgs: [[String: Any]], model: DSModel, onDelta: @MainActor @escaping (String) -> Void) async throws {
        let req = try request(payload(msgs, model: model, stream: true, json: false))
        do {
            let (bytes, resp) = try await URLSession.shared.bytes(for: req)
            if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
                var s = ""
                for try await l in bytes.lines { s += l; if s.count > 2000 { break } }
                try check(resp, s)
            }
            for try await line in bytes.lines {
                try Task.checkCancellation()
                guard line.hasPrefix("data:") else { continue }
                let d = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if d == "[DONE]" { break }
                guard let o = try? JSONSerialization.jsonObject(with: Data(d.utf8)) as? [String: Any],
                      let ch = (o["choices"] as? [[String: Any]])?.first,
                      let delta = ch["delta"] as? [String: Any],
                      let c = delta["content"] as? String, !c.isEmpty else { continue }
                await onDelta(c)
            }
        } catch let e as DSError { throw e
        } catch is CancellationError { throw CancellationError()
        } catch let e as URLError where e.code == .cancelled { throw CancellationError()
        } catch { throw DSError.network(error.localizedDescription) }
    }

    /// One-shot request; returns the content string.
    static func complete(_ msgs: [[String: Any]], model: DSModel, json: Bool = false) async throws -> String {
        let req = try request(payload(msgs, model: model, stream: false, json: json))
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            try check(resp, String(data: data, encoding: .utf8) ?? "")
            guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let ch = (o["choices"] as? [[String: Any]])?.first,
                  let m = ch["message"] as? [String: Any], let c = m["content"] as? String else {
                throw DSError.server(200, "回复格式无法解析")
            }
            return c
        } catch let e as DSError { throw e
        } catch { throw DSError.network(error.localizedDescription) }
    }

    static func test(key: String, model: DSModel) async -> String {
        var r = URLRequest(url: endpoint)
        r.httpMethod = "POST"
        r.timeoutInterval = 30
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("Bearer " + key.trimmingCharacters(in: .whitespacesAndNewlines), forHTTPHeaderField: "Authorization")
        r.httpBody = try? JSONSerialization.data(withJSONObject: [
            "model": model.rawValue, "max_tokens": 5, "thinking": ["type": "disabled"],
            "messages": [["role": "user", "content": "ping"]]] as [String: Any])
        do {
            let (data, resp) = try await URLSession.shared.data(for: r)
            try check(resp, String(data: data, encoding: .utf8) ?? "")
            return "✓ 连接成功（\(model.rawValue)）"
        } catch {
            return "✗ " + ((error as? DSError)?.errorDescription ?? DSError.network(error.localizedDescription).errorDescription!)
        }
    }
}

// MARK: - Context passed in by each screen

struct DSGradeSpec {
    var question: String
    var scheme: String
    var maxMarks: Int
    var images: [UIImage] = []
    /// Called when the student taps 采用 — screens map the score to their own self-mark.
    var apply: ((Int) -> Void)?
}

struct DSContext {
    var key: String               // chat saved per question/card
    var subject: String
    var title: String
    var page: String              // question / card text
    var images: [UIImage] = []    // figures on this page
    var revealed: String? = nil   // answer / solution the student has already seen
    var answer: String? = nil     // answer / scheme not yet shown: sent to DeepSeek, which must not reveal it unasked
    var chapter: String? = nil    // chapter title + card summaries
    var sheetID: String? = nil    // scratch sheet for this set
    var isCard = false
    var grade: DSGradeSpec? = nil
    var scopeNote: String? = nil  // 笔记: what DeepSeek sees; shows the 全文/本页 switch in the panel
    var doc: String? = nil        // PDFs / notes: one conversation per document, whatever the page

    /// The one conversation key for every surface. 设置 › 换题时 = 继续 → one running thread per set
    /// (or per subject for cards / notes); 开新对话 → one thread per question/card/page.
    static func chatKey(_ c: DSContext) -> String {
        if let d = c.doc { return "doc-" + d }
        return UserDefaults.standard.bool(forKey: "ds.keepThread") ? "thread-" + (c.sheetID ?? c.subject) : c.key
    }

    static func subjectName(_ s: String) -> String {
        switch s {
        case "ict": return "ICT"
        case "math", "maths": return "Mathematics"
        case "m2": return "Mathematics M2"
        case "phy", "physics": return "Physics"
        case "chem": return "Chemistry"
        case "zh", "chinese": return "中文"
        default: return s
        }
    }

    static func plain(_ html: String) -> String {
        var s = html.replacingOccurrences(of: "<br>", with: "\n").replacingOccurrences(of: "</p>", with: "\n")
            .replacingOccurrences(of: "</li>", with: "\n")
        s = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (a, b) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")] {
            s = s.replacingOccurrences(of: a, with: b)
        }
        return s.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
    }

    /// Maths/中文 chapter: title + card titles/summaries, trimmed to a budget.
    static func mathChapter(_ c: MChapter, budget: Int? = nil) -> String {
        // 中文: the 範文 notes/cards in full (bigger budget); maths: titles + short summaries.
        let budget = budget ?? (c.isZh ? 14000 : 6000)
        var s = c.label + "\n"
        for k in c.cards {
            let body = [k.s, k.ex, k.rem, k.wo].compactMap { $0 }.filter { !$0.isEmpty }
            let line = "- " + (k.t ?? "") + (body.isEmpty ? "" : "：" + (c.isZh ? body.joined(separator: "；") : String((k.s ?? "").prefix(160))))
            if s.count + line.count > budget { s += "…"; break }
            s += line + "\n"
        }
        return s
    }

    static func ictChapter(_ c: Chapter, budget: Int = 6000) -> String {
        var s = "Ch\(c.n) \(c.t)\(c.tz.isEmpty ? "" : "（\(c.tz)）")\n"
        for k in c.cards {
            let body = plain(k.zh ?? k.en ?? "").replacingOccurrences(of: "\n", with: " ")
            let line = "- " + k.t + "：" + String(body.prefix(160))
            if s.count + line.count > budget { s += "…"; break }
            s += line + "\n"
        }
        return s
    }

    static func ictCard(_ c: Chapter, _ i: Int) -> DSContext {
        let k = c.cards[min(max(0, i), c.cards.count - 1)]
        var page = k.t + "\n" + plain(k.zh ?? k.en ?? "")
        for (j, e) in (k.ex ?? []).enumerated() {
            page += "\n\n例题 \(j + 1)：" + plain(e.q) + "\n解答：" + plain(e.a)
        }
        return DSContext(key: "ict-card-\(c.id)-\(i)", subject: "ict", title: k.t, page: page, chapter: ictChapter(c), isCard: true)
    }

    /// ICT quiz question before 交卷: question + options only, never the answer.
    static func ictItem(_ it: Item, title: String) -> DSContext {
        let L = ["A", "B", "C", "D", "E", "F"]
        var page = plain(it.q)
        if !it.st.isEmpty { page += "\n" + it.st.map { plain($0) }.joined(separator: "\n") }
        if !it.o.isEmpty { page += "\n" + it.o.enumerated().map { "\(L[min($0.offset, 5)]). " + plain($0.element) }.joined(separator: "\n") }
        var imgs: [UIImage] = []
        for u in ([it.fig].compactMap { $0 } + it.figs) where u.isFileURL {
            if let im = UIImage(contentsOfFile: u.path) { imgs.append(im) }
        }
        var ch: String?
        if let id = it.chapterID, let c = Library.shared.chapter(id), !c.isStub { ch = ictChapter(c) }
        var ans = ""
        if it.a >= 0, it.a < it.o.count { ans += "答案：" + L[min(it.a, 5)] + "\n" }
        let ex = plain(it.ez.isEmpty ? it.e : it.ez)
        if !ex.isEmpty { ans += "解析：" + ex }
        return DSContext(key: "ict-q-" + it.key, subject: "ict", title: title, page: page, images: imgs, answer: ans.isEmpty ? nil : ans, chapter: ch)
    }

    static func mathCard(_ c: MChapter, _ i: Int) -> DSContext {
        let k = c.cards[min(max(0, i), c.cards.count - 1)]
        var parts: [String] = []
        if let t = k.t { parts.append(t) }
        if let t = k.s { parts.append(t) }
        if let t = k.ex { parts.append("例子：" + t) }
        if let p = k.pos { parts.append("是：" + p.ex + " " + p.why) }
        if let n = k.neg { parts.append("不是：" + n.ex + " " + n.why) }
        if let t = k.rem { parts.append("记住：" + t) }
        if let t = k.wo { parts.append("注意：" + t) }
        var imgs: [UIImage] = []
        for v in k.vis ?? [] {
            if let f = v.img, let u = MathLibrary.resource(f, "vis"), let im = UIImage(contentsOfFile: u.path) { imgs.append(im) }
        }
        return DSContext(key: "m-card-\(c.id)-\(i)", subject: c.subjectID, title: k.t ?? c.label,
                         page: parts.filter { !$0.isEmpty }.joined(separator: "\n\n"), images: imgs,
                         chapter: mathChapter(c), isCard: true)
    }

    static func scratchImage(_ id: String?) -> UIImage? {
        guard let id, let d = ScratchStore.shared.load(id), let dr = try? InkDrawing(data: d.drawing), !dr.strokes.isEmpty else { return nil }
        let b = dr.bounds.insetBy(dx: -20, dy: -20)
        let scale = min(2, 2400 / max(b.width, b.height, 1))
        var img: UIImage = UIImage()
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            img = dr.image(from: b, scale: scale)
        }
        return img
    }
}

// MARK: - Chat storage (on device, per question)

struct DSMessage: Codable, Identifiable, Hashable {
    var id = UUID()
    var role: String        // user | assistant
    var text: String
    var note: String? = nil // e.g. "附：本页 · 草稿纸"
}

// MARK: - Settings

struct DeepSeekSettingsView: View {
    @State private var key = DSKey.get() ?? ""
    @AppStorage("ds.model") private var model = DSModel.flash.rawValue
    @AppStorage("ds.thinking") private var thinking = false
    @AppStorage("ds.keepThread") private var keepThread = false
    @State private var status: String?
    @State private var testing = false
    @State private var reveal = false
    @State private var confirmClear = false
    @AppStorage("ds.autoDelete") private var autoDelete = 30

    var body: some View {
        Form {
            Section {
                HStack {
                    Group {
                        if reveal { TextField("sk-…", text: $key) } else { SecureField("sk-…", text: $key) }
                    }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())
                    .onSubmit { DSKey.set(key) }
                    .onChange(of: key) { _, v in DSKey.set(v) }
                    Button { reveal.toggle() } label: { Image(systemName: reveal ? "eye.slash" : "eye") }
                        .buttonStyle(.borderless)
                }
                Button {
                    testing = true; status = nil
                    Task { status = await DSClient.test(key: key, model: DSModel(rawValue: model) ?? .flash); testing = false }
                } label: {
                    HStack { Text("测试连接"); Spacer(); if testing { ProgressView() } }
                }
                .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty || testing)
                if let s = status { Text(s).font(.footnote).foregroundStyle(s.hasPrefix("✓") ? Color.green : Color.red) }
            } header: { Text("API key") } footer: {
                Text("Key 只保存在这台设备的钥匙串里，不会同步到其他设备或 Google 账号。在 platform.deepseek.com 申请。")
            }
            .listRowBackground(Color.cardBackground)
            Section {
                Picker("模型", selection: $model) {
                    Text("deepseek-flash（快，可看图）").tag(DSModel.flash.rawValue)
                    Text("deepseek-v4-pro（更强，只看文字）").tag(DSModel.pro.rawValue)
                }
                Toggle("思考模式", isOn: $thinking)
                Picker("换题时", selection: $keepThread) {
                    Text("开新对话（不保留上一题）").tag(false)
                    Text("继续同一个对话").tag(true)
                }
            } footer: {
                Text("flash 能读题目图片和草稿纸；pro 推理更强但不能看图，图片会被略过。思考模式更准但更慢、更贵。")
            }
            .listRowBackground(Color.cardBackground)
            Section {
                Text("按 DeepSeek 用量计费，直接从你的 DeepSeek 账户扣。flash 大约每百万输入 token US$0.15–0.30、输出 US$0.6–1.2；问一题通常不到 US$0.001，附图会多一些。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("删除所有对话记录", role: .destructive) { confirmClear = true }
            } header: { Text("用量") }
            .listRowBackground(Color.cardBackground)
            Section {
                Picker("自动删除对话", selection: $autoDelete) {
                    Text("7 天").tag(7); Text("30 天").tag(30); Text("90 天").tag(90); Text("永不").tag(0)
                }
                .onChange(of: autoDelete) { _, _ in DSStore.shared.prune() }
            } footer: { Text("按最后一次使用时间计算。") }
            .listRowBackground(Color.cardBackground)
            Section {
                NavigationLink("系统提示词") { DSPromptEditor() }
            }
            .listRowBackground(Color.cardBackground)
        }
        .appList()
        .navigationTitle("DeepSeek")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("删除所有 DeepSeek 对话？（会同步删除其他设备上的；批改和分析记录保留）", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("删除", role: .destructive) { DSStore.shared.clearChats() }
        }
    }
}

// MARK: - Entry: toolbar button + inspector (sheet on compact)

extension View {
    /// Adds a 问 DeepSeek toolbar button and side panel. The context is only built when the panel is open.
    func deepSeek(_ ctx: @autoclosure @escaping () -> DSContext?) -> some View { modifier(DeepSeekEntry(make: ctx)) }
}

/// Remembered display mode for the panel on iPad: sheet, or pinned as a trailing column inside the screen.
@Observable
final class DSDock {
    static let shared = DSDock()
    var pinned = UserDefaults.standard.object(forKey: "ds.pinned") as? Bool ?? true { didSet { UserDefaults.standard.set(pinned, forKey: "ds.pinned") } }
    var visible = UserDefaults.standard.object(forKey: "ds.pinned.visible") as? Bool ?? false { didSet { UserDefaults.standard.set(visible, forKey: "ds.pinned.visible") } }
    var width = max(320, UserDefaults.standard.double(forKey: "ds.pinned.width")) { didSet { UserDefaults.standard.set(width, forKey: "ds.pinned.width") } }

    /// If the last session didn't end cleanly (crash) while pinned, fall back to sheet mode.
    init() {
        let d = UserDefaults.standard
        if (d.object(forKey: "ds.pinned") as? Bool ?? true) && d.object(forKey: "ds.cleanExit") as? Bool == false { pinned = false }
        d.set(false, forKey: "ds.cleanExit")
        for n in [UIApplication.didEnterBackgroundNotification, UIApplication.willTerminateNotification] {
            NotificationCenter.default.addObserver(forName: n, object: nil, queue: .main) { _ in d.set(true, forKey: "ds.cleanExit") }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in d.set(false, forKey: "ds.cleanExit") }
    }
}

/// Per-screen entry. Everything stays inside the screen: no state at the root, no nested NavigationStack when pinned.
struct DeepSeekEntry: ViewModifier {
    let make: () -> DSContext?
    @State private var open = false
    @State private var dragStart: Double?
    @State private var liveWidth: Double?
    @Environment(\.horizontalSizeClass) private var hsc
    private var dock: DSDock { DSDock.shared }
    /// Pinned mode is off until it has been verified on device.
    static let pinEnabled = true
    private var showPinned: Bool { Self.pinEnabled && hsc == .regular && dock.pinned && dock.visible }

    func body(content: Content) -> some View {
        content
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        if Self.pinEnabled && hsc == .regular && dock.pinned { withAnimation(.smooth(duration: 0.35)) { dock.visible.toggle() } }
                        else { open = true }
                    } label: { Label("问 DeepSeek", systemImage: "sparkles") }
                        .accessibilityLabel("问 DeepSeek")
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .padAskDS)) { _ in
                if Self.pinEnabled && hsc == .regular && dock.pinned { withAnimation(.smooth(duration: 0.35)) { dock.visible = true } }
                else { open = true }
            }
            .safeAreaInset(edge: .trailing, spacing: 0) {
                if showPinned {
                    // Floating Liquid Glass panel, inset from the edges like the iOS 26 sidebar.
                    // Stable identity: the panel follows the page by swapping its context, never by being rebuilt.
                    DSLazyPanel(make: make, embedded: true, close: { withAnimation(.smooth(duration: 0.35)) { dock.visible = false } },
                                togglePin: { withAnimation(.smooth(duration: 0.35)) { dock.pinned = false; open = true } })
                        .frame(width: liveWidth ?? dock.width)
                        .frame(maxHeight: .infinity)
                        .transaction { if liveWidth != nil { $0.animation = nil } }
                        .dsSidebarGlass()
                        .overlay(alignment: .leading) {
                            Capsule().fill(.secondary.opacity(0.5)).frame(width: 4, height: 36)
                                .frame(width: 18, height: 120).contentShape(Rectangle())
                                .offset(x: -9)
                                .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global).onChanged { v in
                                    if dragStart == nil { dragStart = dock.width }
                                    var t = Transaction(); t.disablesAnimations = true
                                    withTransaction(t) { liveWidth = min(640, max(300, (dragStart ?? dock.width) - v.translation.width)) }
                                }.onEnded { _ in
                                    if let w = liveWidth { dock.width = w }
                                    liveWidth = nil; dragStart = nil
                                })
                                .accessibilityLabel("调整宽度")
                        }
                        .padding(8)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .sheet(isPresented: $open) {
                DSLazyPanel(make: make, embedded: false, close: { open = false },
                            togglePin: Self.pinEnabled && hsc == .regular ? {
                                open = false
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                    withAnimation(.snappy) { dock.pinned = true; dock.visible = true }
                                }
                            } : nil)
                .presentationDetents([.medium, .large])
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
            }
    }
}

/// Builds the page context when shown; if the page content is still downloading, waits and retries.
struct DSLazyPanel: View {
    let make: () -> DSContext?
    var live: DSContext? = nil
    var embedded = false
    var close: () -> Void
    var togglePin: (() -> Void)? = nil
    @State private var ctx: DSContext?
    @State private var gaveUp = false
    var body: some View {
        Group {
            if let ctx {
                DeepSeekPanel(ctx: ctx, embedded: embedded, close: close, togglePin: togglePin, refresh: make)
            } else if gaveUp {
                ContentUnavailableView("这一页暂时没有内容可以问", systemImage: "sparkles")
            } else {
                ProgressView("正在载入本页内容…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            // Let the panel appear first; the context (page text, scratch snapshot…) is built after the first frame,
            // never inside a parent's body on every render.
            try? await Task.sleep(nanoseconds: 50_000_000)
            var found = false
            for _ in 0..<40 {
                if let c = make(), !c.page.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !c.images.isEmpty { ctx = c; found = true; break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            if !found { if let c = make() { ctx = c } else { gaveUp = true } }
            // Follow question changes at 1 Hz (cheap key compare) instead of rebuilding on every render.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if let c = make(), c.key != ctx?.key, !c.page.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !c.images.isEmpty { ctx = c; gaveUp = false }
            }
        }
    }
}

// MARK: - Panel

struct DeepSeekPanel: View {
    let ctx: DSContext
    var embedded = false
    var close: () -> Void
    var togglePin: (() -> Void)? = nil
    /// Rebuilds the context at send time, so 本页 is always the question on screen now (not the 1 s poll's copy).
    var refresh: (() -> DSContext?)? = nil
    @State private var msgs: [DSMessage] = []
    @State private var input = ""
    @State private var loadedKey = ""
    @State private var follow = true
    @State private var atBottom = true
    @State private var task: Task<Void, Never>?
    @State private var error: String?
    @State private var usePage = true
    @State private var useChapter = true
    @State private var useScratch = false
    @State private var grading = false
    @State private var grade: DSGradeResult?
    @State private var showSettings = false
    @State private var showHistory = false
    @AppStorage("ds.model") private var modelRaw = DSModel.flash.rawValue
    @State private var focused = false

    private var model: DSModel { DSModel(rawValue: modelRaw) ?? .flash }
    private var busy: Bool { task != nil || grading }

    @AppStorage("notes.dsScope") private var noteScope = "all"
    @AppStorage("notes.dsRange") private var noteRange = ""
    @ViewBuilder private var scopeRow: some View {
        if let s = ctx.scopeNote {
            HStack(spacing: 8) {
                Text(s).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 4)
                if noteScope == "range" {
                    DSRangeWheels(range: $noteRange, count: ctx.doc.flatMap { $0.hasPrefix("note-") ? NoteStore.shared.docs[String($0.dropFirst(5))]?.pages.count : nil } ?? 1)
                }
                Picker("", selection: $noteScope) { Text("全文").tag("all"); Text("本页").tag("page"); Text("范围").tag("range") }
                    .pickerStyle(.segmented).frame(width: 170).controlSize(.small)
            }
            .padding(.horizontal, 14).padding(.vertical, 6)
            Divider()
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            scopeRow
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if !DSKey.has { noKey }
                        if msgs.isEmpty && grade == nil { intro }
                        ForEach(msgs) { m in DSBubble(msg: m).id(m.id) }
                        if let g = grade { DSGradeCard(result: g, spec: ctx.grade).id("grade") }
                        if let e = error {
                            Label(e, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.red)
                        }
                        Color.clear.frame(height: 1).id("end")
                            .onAppear { atBottom = true; follow = true }
                            .onDisappear { atBottom = false }
                    }
                    .padding()
                }
                .scrollDismissesKeyboard(.interactively)
                // Dragging up stops auto-follow; reaching the bottom again resumes it.
                .simultaneousGesture(DragGesture(minimumDistance: 8).onChanged { v in if v.translation.height > 0 { follow = false } })
                .onChange(of: msgs.last?.text) { if follow { proxy.scrollTo("end", anchor: .bottom) } }
                .onChange(of: msgs.count) { follow = true; proxy.scrollTo("end", anchor: .bottom) }
                .overlay(alignment: .bottom) {
                    if !atBottom && !msgs.isEmpty {
                        Button { follow = true; withAnimation { proxy.scrollTo("end", anchor: .bottom) } } label: {
                            Image(systemName: "arrow.down").font(.body.weight(.semibold)).frame(width: 36, height: 36)
                        }
                        .glassButton().buttonBorderShape(.circle).padding(.bottom, 10)
                        .accessibilityLabel("跳到最新")
                        .transition(.opacity)
                    }
                }
                .onChange(of: grade?.summary) { _, v in if v != nil { withAnimation { proxy.scrollTo("grade", anchor: .top) } } }
            }
            Divider()
            composer
        }
    }

    private var menu: some View {
        Menu {
            if let togglePin {
                Button { togglePin() } label: {
                    embedded ? Label("改为弹出窗口", systemImage: "rectangle.bottomhalf.inset.filled") : Label("固定到侧边", systemImage: "sidebar.right")
                }
                Divider()
            }
            Picker(selection: $modelRaw) {
                ForEach(DSModel.allCases) { Text($0.rawValue).tag($0.rawValue) }
            } label: { Label("模型", systemImage: "cpu") }
            .pickerStyle(.menu)
            Button { showHistory = true } label: { Label("历史", systemImage: "clock") }
            Button { showSettings = true } label: { Label("DeepSeek 设置", systemImage: "gearshape") }
            Divider()
            Button(role: .destructive) { task?.cancel(); msgs = []; grade = nil; DSStore.shared.chats[chatKey] = nil; UserDefaults.standard.removeObject(forKey: "ds.chap." + DSContext.chatKey(ctx)) } label: {
                Label("清空这题的对话", systemImage: "trash")
            }
        } label: { Label("选项", systemImage: "ellipsis.circle") }
    }

    /// Toolbar buttons grouped in a single Liquid Glass capsule, like the system sidebar's toolbar.
    @ViewBuilder private var dsToolbarCapsule: some View {
        let row = HStack(spacing: 0) {
            menu.labelStyle(.iconOnly).frame(width: 44, height: 44)
            Button { close() } label: { Label("收起", systemImage: "sidebar.trailing").labelStyle(.iconOnly).frame(width: 44, height: 44) }
        }
        .font(.body.weight(.medium))
        .buttonStyle(.borderless)
        .padding(.horizontal, 2)
        if #available(iOS 26.0, *) {
            GlassEffectContainer { row.glassEffect(.regular.interactive(), in: .capsule) }
        } else {
            row.glassBackground(Capsule())
        }
    }

    var body: some View {
        Group {
            if embedded {
                // Pinned column: no NavigationStack (it sits inside the screen's own stack).
                // Same look as the left sidebar: toolbar buttons in one glass capsule, then a large title, no divider.
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 0) {
                        Spacer()
                        dsToolbarCapsule
                    }
                    .padding(.horizontal, 12).padding(.top, 6)
                    Text("DeepSeek").font(.largeTitle.bold()).lineLimit(1)
                        .padding(.horizontal, 20).padding(.top, 2).padding(.bottom, 6)
                    content
                }
                .sheet(isPresented: $showSettings) { NavigationStack { DeepSeekSettingsView() } }
                .sheet(isPresented: $showHistory) { NavigationStack { DSHistoryView(scope: ctx.key) } }
            } else {
                NavigationStack {
                    content
                        .navigationTitle("DeepSeek")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) { menu }
                            ToolbarItem(placement: .confirmationAction) { Button("完成") { close() } }
                        }
                        .navigationDestination(isPresented: $showSettings) { DeepSeekSettingsView() }
                        .navigationDestination(isPresented: $showHistory) { DSHistoryView(scope: ctx.key) }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .padAskDS)) { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { focused = true }
        }
        .onAppear { msgs = DSStore.shared.chats[chatKey]?.msgs ?? []; loadedKey = chatKey; grade = DSStore.shared.history(ctx.key, "grade").first.flatMap { DSGradeResult.parse($0.body, max: ctx.grade?.maxMarks ?? 0) }; useScratch = false }
        .onChange(of: ctx.key) { _, _ in
            // New question: swap only what belongs to it. Input text stays; with 继续 the thread (same key) stays as is.
            grade = DSStore.shared.history(ctx.key, "grade").first.flatMap { DSGradeResult.parse($0.body, max: ctx.grade?.maxMarks ?? 0) }
            guard chatKey != loadedKey else { return }
            task?.cancel(); task = nil
            msgs = DSStore.shared.chats[chatKey]?.msgs ?? []
            loadedKey = chatKey; error = nil
        }
        .onDisappear { task?.cancel() }
    }

    private var noKey: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("先填 API key").font(.headline)
            Text("在 设置 → DeepSeek 填入你的 key 才能使用。").font(.callout).foregroundStyle(.secondary)
            Button("打开 DeepSeek 设置") { showSettings = true }.glassButton(prominent: true)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(ctx.title).font(.headline)
            Text("会附上本页内容。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var quick: [(String, String)] {
        var q: [(String, String)] = []
        if ctx.isCard {
            q.append(("解释这张卡", "用简单的话解释这张知识卡，再说一个考试常见的考法。"))
            q.append(("再举一个例子", "再举一个和这张卡相关的例子，附完整解答。"))
        } else {
            q.append(("给我提示（不给答案）", "我卡住了。只给我下一步的提示，不要给答案，也不要写出完整解法。"))
            q.append(("讲解这题", "一步一步讲解这道题，按课本方法，指出容易错的地方。"))
            q.append(("再举一个例子", "举一个用同样方法的例子，附完整解答。"))
        }
        q.append(("出一道类似题", "出一道同类型、难度相近的 DSE 风格题目。先只给题目，不要给答案，我做完再问你。"))
        return q
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    chip("本页", on: $usePage)
                    if ctx.chapter != nil { chip("本章", on: $useChapter) }
                    if ctx.sheetID != nil { chip("草稿纸", on: $useScratch, icon: "scribble") }
                    if ctx.grade != nil {
                        Button { runGrade() } label: { Label("DeepSeek 批改", systemImage: "checkmark.seal").lineLimit(1).fixedSize() }
                            .glassButton().controlSize(.small).disabled(busy)
                    }
                }
                .padding(.horizontal, 2).padding(.vertical, 2)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(quick, id: \.0) { q in
                        Button { send(q.1, shown: q.0) } label: { Text(q.0).lineLimit(1).fixedSize() }
                            .glassButton().controlSize(.small).disabled(busy)
                    }
                }
                .padding(.horizontal, 2).padding(.vertical, 2)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            HStack(alignment: .center, spacing: 6) {
                DSInput(text: $input, focused: $focused) { send(input, shown: input) }
                    .padding(.leading, 16).padding(.vertical, 8)
                    .frame(minHeight: 44)
                let empty = input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || grading
                Group {
                    if task != nil {
                        Button { task?.cancel(); task = nil } label: {
                            Image(systemName: "stop.fill").font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white).frame(width: 30, height: 30)
                                .background(Color.accentColor, in: Circle())
                        }
                        .accessibilityLabel("停止")
                    } else {
                        Button { send(input, shown: input) } label: {
                            Image(systemName: "arrow.up").font(.system(size: 14, weight: .bold))
                                .foregroundStyle(.white).frame(width: 30, height: 30)
                                .background(empty ? Color.secondary.opacity(0.35) : Color.accentColor, in: Circle())
                        }
                        .accessibilityLabel("发送")
                        .disabled(empty)
                    }
                }
                .buttonStyle(.plain)
                .contentShape(Circle())
                .padding(.trailing, 7)
            }
            .dsGlassCapsule()
        }
        .padding(10)
    }

    private func chip(_ t: String, on: Binding<Bool>, icon: String? = nil) -> some View {
        Toggle(isOn: on) {
            if let icon { Label(t, systemImage: icon) } else { Text(t) }
        }
        .toggleStyle(.button)
        .glassButton()
        .controlSize(.small)
    }

    /// 设置 › 换题时: per-question chat (default) or one running chat for the set/subject.
    private var chatKey: String { DSContext.chatKey(ctx) }

    private func contextPart(_ ctx: DSContext, chapter: Bool = true, page: Bool = true) -> DSPart {
        var s = "科目：\(DSContext.subjectName(ctx.subject))\n"
        var imgs: [UIImage] = []
        if chapter, useChapter, let c = ctx.chapter {
            // 保留旧对话: the thread keeps the 本章 block from its first turn (one block, never re-added per question).
            if UserDefaults.standard.bool(forKey: "ds.keepThread") {
                let k = "ds.chap." + DSContext.chatKey(ctx)
                let first = UserDefaults.standard.string(forKey: k) ?? { UserDefaults.standard.set(c, forKey: k); return c }()
                s += "\n【本章概要（本对话开始时）】\n" + first + "\n"
            } else {
                s += "\n【本章概要】\n" + c + "\n"
            }
        }
        if page, usePage {
            s += "\n【本页：\(ctx.title)】\n" + ctx.page + "\n"
            if let r = ctx.revealed { s += "\n【答案 / 解析（学生已看到）】\n" + r + "\n" }
            else if let a = ctx.answer, !a.isEmpty {
                s += "\n【参考答案 / 评分标准 / 解析（学生还没看到。正常提问时可以直接用来回答和讲解；只有学生只要提示时才不能说出答案）】\n" + a + "\n"
            }
            imgs += ctx.images
        }
        if page, useScratch, let img = DSContext.scratchImage(ctx.sheetID) {
            s += "\n（附图：学生的草稿纸手写过程）\n"
            imgs.append(img)
        }
        if !imgs.isEmpty && !model.vision { s += "\n（本页有图片，但当前模型不能看图。）\n" }
        return DSPart(text: s, images: imgs)
    }

    private func send(_ text: String, shown: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, task == nil else { return }
        guard DSKey.has else { error = DSError.noKey.errorDescription; return }
        error = nil
        input = ""
        var notes: [String] = []
        if usePage { notes.append("本页") }
        if useChapter && ctx.chapter != nil { notes.append("本章") }
        if useScratch && ctx.sheetID != nil { notes.append("草稿纸") }
        if msgs.isEmpty { UserDefaults.standard.removeObject(forKey: "ds.chap." + DSContext.chatKey(ctx)) }   // new thread: fresh 本章
        let history = msgs
        msgs.append(DSMessage(role: "user", text: shown == text ? t : shown, note: notes.isEmpty ? nil : "附：" + notes.joined(separator: " · ")))
        msgs.append(DSMessage(role: "assistant", text: ""))
        // The question on screen right now, built synchronously at send time.
        let cur: DSContext = {
            if let c = refresh?(), !c.page.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !c.images.isEmpty { return c }
            return ctx
        }()
        let qKey = "ds.lastQ." + DSContext.chatKey(ctx)
        let switched = !history.isEmpty && (UserDefaults.standard.string(forKey: qKey) ?? cur.key) != cur.key
        UserDefaults.standard.set(cur.key, forKey: qKey)
        let head = contextPart(cur, chapter: true, page: false)
        let pagePart = contextPart(cur, chapter: false, page: true)
        let m = model
        var payload: [[String: Any]] = [["role": "system", "content": DSClient.systemPrompt]]
        payload.append(DSClient.message("user", DSPart(text: head.text, images: []), vision: m.vision))
        payload.append(["role": "assistant", "content": "好的。"])
        // History by token budget (~32K tokens; CJK ≈ 1 token/char, other text ≈ 4 chars/token), newest first.
        func toks(_ t: String) -> Int { t.unicodeScalars.reduce(0) { $0 + ($1.value > 0x2E7F ? 4 : 1) } / 4 + 4 }
        var budget = 32_000, kept: [DSMessage] = []
        for h in history.reversed() where !h.text.isEmpty { let c = toks(h.text); if c > budget { break }; budget -= c; kept.append(h) }
        for h in kept.reversed() { payload.append(["role": h.role, "content": h.text]) }
        // Current 本页 goes AFTER the history, right before the question, so the old question can't dominate.
        var lead = ""
        if switched { lead = "学生现在切换到新题：\(cur.title)（\(cur.key)）。以下问题都关于这题，忽略前面的题目，除非学生提到。\n" }
        let pageText = (usePage || useScratch) ? pagePart.text.components(separatedBy: "\n").dropFirst().joined(separator: "\n") : ""
        payload.append(DSClient.message("user", DSPart(text: lead + pageText + "\n【学生的问题】\n" + t, images: pagePart.images), vision: m.vision))
        task = Task {
            // Tokens are buffered and flushed ~10×/s so the list isn't re-laid out per token.
            let b = DSBuffer()
            do {
                try await DSClient.stream(payload, model: m) { d in
                    b.text += d
                    if Date().timeIntervalSince(b.last) > 0.1, let i = msgs.indices.last { msgs[i].text += b.text; b.text = ""; b.last = Date() }
                }
            } catch is CancellationError {
            } catch {
                self.error = (error as? DSError)?.errorDescription ?? error.localizedDescription
            }
            if !b.text.isEmpty, let i = msgs.indices.last { msgs[i].text += b.text; b.text = "" }
            if let l = msgs.last, l.role == "assistant", l.text.isEmpty { msgs.removeLast() }
            DSStore.shared.chats[chatKey] = msgs.isEmpty ? nil : DSChat(title: ctx.title, t: Date().timeIntervalSince1970, msgs: msgs)
            task = nil
        }
    }

    private func runGrade() {
        guard let g = ctx.grade else { return }
        guard DSKey.has else { error = DSError.noKey.errorDescription; return }
        error = nil; grading = true; grade = nil
        let m = model
        var imgs = g.images
        if let s = DSContext.scratchImage(ctx.sheetID) { imgs.append(s) }
        let prompt = """
        请按评分标准批改学生的作答（学生作答在附图的草稿纸上，同一张草稿纸可能有其他题目，只看这一题；如果看不到这一题的作答就在 summary 说明并给 0 分）。\(g.maxMarks > 0 ? "满分 \(g.maxMarks) 分。" : "按 DSE 习惯自行定出各评分点和满分。")
        只输出 JSON。数学式用 $...$（行内）或 $$...$$，在 JSON 字符串里反斜杠要写成两个，例如 "$\\\\frac{1}{2}$"、"$x^2\\\\times 3$"。格式：
        {"points":[{"point":"评分点","awarded":0,"max":1,"comment":"简短评语"}],"score":0,"max":\(g.maxMarks > 0 ? g.maxMarks : 4),"summary":"一两句总评，指出最关键的错误"}

        【题目】
        \(g.question)

        【评分标准 / 参考答案】
        \(g.scheme)
        """
        let payload: [[String: Any]] = [
            ["role": "system", "content": DSClient.systemPrompt + "\n你现在是严格但公平的 DSE 阅卷员。"],
            DSClient.message("user", DSPart(text: prompt, images: imgs), vision: m.vision)
        ]
        Task {
            do {
                let s = try await DSClient.complete(payload, model: m, json: true)
                if let r = DSGradeResult.parse(s, max: g.maxMarks) { grade = r; DSStore.shared.add("grade", scope: ctx.key, title: ctx.title, body: s) }
                else { error = "批改结果无法解析，再试一次。" }
            } catch {
                self.error = (error as? DSError)?.errorDescription ?? error.localizedDescription
            }
            grading = false
        }
    }
}

// MARK: - Grading result

struct DSGradeResult {
    struct Point: Identifiable { let id = UUID(); let point: String; let awarded: Double; let max: Double; let comment: String }
    var points: [Point]
    var score: Int
    var max: Int
    var summary: String

    static func parse(_ s: String, max: Int) -> DSGradeResult? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if let a = t.firstIndex(of: "{"), let b = t.lastIndex(of: "}") { t = String(t[a...b]) }
        guard let o = DSJSON.object(t) else { return nil }
        func num(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? Double(v as? String ?? "") ?? 0 }
        let pts = (o["points"] as? [[String: Any]] ?? []).map {
            Point(point: $0["point"] as? String ?? "", awarded: num($0["awarded"]), max: num($0["max"]), comment: $0["comment"] as? String ?? "")
        }
        var sc = Int(num(o["score"]).rounded())
        if o["score"] == nil { sc = Int(pts.reduce(0) { $0 + $1.awarded }.rounded()) }
        let full = max > 0 ? max : Swift.max(1, Int(num(o["max"]).rounded()), Int(pts.reduce(0) { $0 + $1.max }.rounded()))
        return DSGradeResult(points: pts, score: Swift.max(0, Swift.min(sc, full)), max: full, summary: o["summary"] as? String ?? "")
    }
}

struct DSGradeCard: View {
    let result: DSGradeResult
    let spec: DSGradeSpec?
    @State private var applied = false
    private func f(_ x: Double) -> String { x == x.rounded() ? String(Int(x)) : String(format: "%.1f", x) }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("DeepSeek 批改（仅供参考）", systemImage: "checkmark.seal").font(.subheadline.bold())
                Spacer()
                Text("\(result.score)/\(result.max)").font(.title3.bold().monospacedDigit())
            }
            ForEach(result.points) { p in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline) {
                        Image(systemName: p.awarded >= p.max && p.max > 0 ? "checkmark.circle.fill" : (p.awarded > 0 ? "circle.lefthalf.filled" : "xmark.circle"))
                            .foregroundStyle(p.awarded >= p.max && p.max > 0 ? Color.green : (p.awarded > 0 ? Color.orange : Color.red))
                        DSMarkdown(text: p.point)
                        Spacer()
                        Text("\(f(p.awarded))/\(f(p.max))").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    if !p.comment.isEmpty { DSMarkdown(text: p.comment).foregroundStyle(.secondary).padding(.leading, 26) }
                }
            }
            if !result.summary.isEmpty { DSMarkdown(text: result.summary) }
            if let a = spec?.apply {
                Button { a(result.score); applied = true } label: {
                    Label(applied ? "已填入自评（可以再改）" : "采用这个分数作自评", systemImage: applied ? "checkmark" : "square.and.arrow.down")
                }
                .glassButton().disabled(applied)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - Reply rendering: Markdown + LaTeX + code blocks

struct DSBubble: View {
    let msg: DSMessage
    @State private var copied = false
    var body: some View {
        if msg.role == "user" {
            VStack(alignment: .trailing, spacing: 3) {
                Text(msg.text).padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .textSelection(.enabled)
                if let n = msg.note { Text(n).font(.caption2).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if msg.text.isEmpty { ProgressView().padding(.vertical, 4) }
                else { DSMarkdown(text: msg.text) }
                if !msg.text.isEmpty {
                    Button {
                        UIPasteboard.general.string = msg.text; copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                    } label: { Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc").font(.caption) }
                    .buttonStyle(.borderless).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct DSMarkdown: View {
    let text: String
    enum Seg: Hashable { case text(String), code(String, String) }

    static func segments(_ s: String) -> [Seg] {
        var out: [Seg] = []
        let parts = s.components(separatedBy: "```")
        for (i, p) in parts.enumerated() {
            if i % 2 == 1 {
                var lines = p.components(separatedBy: "\n")
                let lang = lines.isEmpty ? "" : lines.removeFirst().trimmingCharacters(in: .whitespaces)
                let body = lines.joined(separator: "\n").trimmingCharacters(in: .newlines)
                if ["latex", "tex", "math", "katex"].contains(lang.lowercased()) {
                    out.append(.text("$$" + body.replacingOccurrences(of: "$", with: "") + "$$"))
                } else {
                    out.append(.code(lang, body))
                }
            } else if !p.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out.append(.text(normalize(p)))
            }
        }
        return out
    }

    /// \( \) \[ \] → $ / $$; markdown headings → bold; bullets → •.
    static func normalize(_ s: String) -> String {
        // Escaped dollars (money) must not count as math delimiters.
        let money = "\u{E000}"
        var t = s.replacingOccurrences(of: "\\$", with: money)
        // \[ \] and \( \) delimiters → $$ / $ (only when they're delimiters, not \left[ / \big( etc.).
        t = t.replacingOccurrences(of: #"(?<![A-Za-z])\\\[([\s\S]*?)\\\]"#, with: "\n\\$\\$$1\\$\\$\n", options: .regularExpression)
        t = t.replacingOccurrences(of: #"(?<![A-Za-z])\\\(([\s\S]*?)\\\)"#, with: "\\$$1\\$", options: .regularExpression)
        // Markdown emphasis wrapped around maths (**$x$ 是…**) would leave stray ** once maths is split out: drop it.
        t = t.replacingOccurrences(of: #"\*\*([^*\n]*\$[^*\n]*)\*\*"#, with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: "(?m)^#{1,6}\\s*(.+)$", with: "**$1**", options: .regularExpression)
        t = t.replacingOccurrences(of: "(?m)^(\\s*)[-*]\\s+", with: "$1• ", options: .regularExpression)
        t = t.replacingOccurrences(of: "(?m)^---+\\s*$", with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "`([^`\\n]+)`", with: "$1", options: .regularExpression)
        t = wrapBareTeX(t)
        // Escaped dollars come back as a literal "\$" (the inline renderer shows it as $).
        t = t.replacingOccurrences(of: money, with: "\\$")
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Outside $…$: wrap obvious bare TeX (\frac{..}{..}, \sqrt{..}, x^{..}, \alpha …) in $; while streaming,
    /// an unclosed trailing $ is shown as plain text until its closing $ arrives.
    /// $$…$$ blocks are tokens of their own (they may span lines and never count toward inline $ parity);
    /// inline $ pairing is then done per line, so one stray $ can't flip everything after it.
    static func wrapBareTeX(_ s: String) -> String {
        let d = s.components(separatedBy: "$$")
        var out = ""
        for (i, seg) in d.enumerated() {
            let inDisplay = i % 2 == 1
            if inDisplay {
                if i == d.count - 1 { out += "$$" + seg }        // unclosed display while streaming: leave as is
                else { out += "$$" + seg + "$$" }
                continue
            }
            out += seg.components(separatedBy: "\n").map(inlineLine).joined(separator: "\n")
        }
        return out
    }
    /// One line outside display maths: balance single $ (an unmatched last $ becomes a literal \$), wrap bare TeX.
    static func inlineLine(_ line: String) -> String {
        var l = line
        if l.filter({ $0 == "$" }).count % 2 == 1, let r = l.range(of: "$", options: .backwards) { l.replaceSubrange(r, with: "\u{E000}") }
        return wrapInline(l)
    }
    static func wrapInline(_ s: String) -> String {
        var parts = s.components(separatedBy: "$")
        // Odd number of parts = balanced. Even = one unclosed $: join the tail back as plain text.
        var tail = ""
        if parts.count % 2 == 0, let last = parts.popLast() { tail = last }
        for i in stride(from: 0, to: parts.count, by: 2) where parts[i].contains("\\") || parts[i].contains("^") || parts[i].contains("_") {
            parts[i] = parts[i].components(separatedBy: "\n").map(wrapLine).joined(separator: "\n")
        }
        return parts.joined(separator: "$") + tail
    }

    private static let texChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789\\^_{}!,=+-/()[]|.<>'* ")
    /// A word that is clearly maths: a \command, ^ or _, or an = / operator between numbers.
    private static func texWord(_ w: Substring) -> Bool {
        if w.contains("\\") || w.contains("^") || w.contains("_") { return true }
        return w.range(of: #"^[A-Za-z0-9()]+[=+*/<>][A-Za-z0-9()]+"#, options: .regularExpression) != nil
    }
    private static func connector(_ w: Substring) -> Bool {
        w.range(of: #"^([=+\-*/<>(),!]|[0-9.]+|[A-Za-z])$"#, options: .regularExpression) != nil
    }
    /// Wraps maximal runs of TeX (bounded by CJK / other text) in $…$. Markdown list markers stay outside.
    private static func wrapLine(_ line: String) -> String {
        var out = ""
        var chunk = ""
        func flush() {
            guard !chunk.isEmpty else { return }
            defer { chunk = "" }
            guard chunk.contains("\\") || chunk.contains("^") || chunk.contains("_") || chunk.contains("=") else { out += chunk; return }
            let lead = chunk.prefix { $0 == " " }
            var body = chunk.dropFirst(lead.count)
            var marker = ""
            if out.trimmingCharacters(in: .whitespaces).isEmpty, let m = body.range(of: #"^([-*•]|\d+[.)])\s+"#, options: .regularExpression) {
                marker = String(body[m]); body = body[m.upperBound...]
            }
            let words = body.split(separator: " ", omittingEmptySubsequences: false)
            var res: [String] = []
            var run: [Substring] = []
            var pend: [Substring] = []
            func endRun() {
                if !run.isEmpty {
                    var r = run.map(String.init).joined(separator: " ")
                    var trail = ""
                    while let l = r.last, ",.".contains(l) { trail = String(l) + trail; r.removeLast() }
                    res.append("$" + r + "$" + trail)
                }
                res += pend.map(String.init); run = []; pend = []
            }
            for w in words {
                if texWord(w) { run += pend; pend = []; run.append(w) }
                else if !run.isEmpty && connector(w) { pend.append(w) }
                else { endRun(); res.append(String(w)) }
            }
            endRun()
            out += String(lead) + marker + res.joined(separator: " ")
        }
        for ch in line {
            if ch.unicodeScalars.allSatisfy({ texChars.contains($0) }) { chunk.append(ch) }
            else { flush(); out.append(ch) }
        }
        flush()
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(Self.segments(text).enumerated()), id: \.offset) { _, s in
                switch s {
                case .text(let t): MathText(text: t, size: 16)
                case .code(let l, let c): CodeBlock(text: c, lang: l)
                }
            }
        }
    }
}


extension View {
    /// iOS 26 Messages-style glass input capsule; material capsule before iOS 26.
    @ViewBuilder func dsGlassCapsule() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        } else {
            self.glassBackground(RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
    }
}


/// JSON from the model with LaTeX inside strings: repairs single backslashes (\frac → \\frac) before parsing,
/// so \f, \t, \b, \n, \r at the start of a LaTeX command aren't eaten as JSON escapes.
enum DSJSON {
    static func repair(_ t: String) -> String {
        // A backslash (not already escaped) followed by 2+ letters is a LaTeX command, except a real \n / \t before CJK etc.
        let re = try! NSRegularExpression(pattern: #"(?<!\\)\\(?=[A-Za-z]{2,})"#)
        let ns = t as NSString
        return re.stringByReplacingMatches(in: t, range: NSRange(location: 0, length: ns.length), withTemplate: #"\\\\"#)
    }
    static func object(_ t: String) -> [String: Any]? {
        if let o = try? JSONSerialization.jsonObject(with: Data(repair(t).utf8)) as? [String: Any] { return o }
        return try? JSONSerialization.jsonObject(with: Data(t.utf8)) as? [String: Any]
    }
}


extension View {
    /// Sidebar-style floating glass (iOS 26); thick material card before.
    @ViewBuilder func dsSidebarGlass() -> some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        if #available(iOS 26.0, *) {
            self.clipShape(shape).glassEffect(.regular, in: shape)
        } else {
            self.glassBackground(shape).clipShape(shape).shadow(color: .black.opacity(0.2), radius: 10)
        }
    }
}

final class DSBuffer { var text = ""; var last = Date() }


/// DeepSeek input: Return confirms an IME candidate while composing and only sends when nothing is being composed;
/// stays focused after sending; while it holds focus, the big-screen canvases don't take first responder back.
struct DSInput: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    var submit: () -> Void
    /// "DeepSeek input keeps focus" — only true while that text view is really on screen
    /// (a stuck flag used to block every canvas from taking the pen).
    static var holding: Bool {
        get { _holding && (live?.window != nil) }
        set { _holding = newValue }
    }
    private static var _holding = false
    static weak var live: UITextView?
    func makeUIView(context: Context) -> UITextView {
        let v = UITextView()
        DSInput.live = v
        v.font = .preferredFont(forTextStyle: .body); v.backgroundColor = .clear
        v.isScrollEnabled = false; v.textContainerInset = UIEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        v.returnKeyType = .send; v.delegate = context.coordinator
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let ph = UILabel(); ph.text = "问点什么…"; ph.textColor = .placeholderText; ph.font = v.font; ph.tag = 77
        ph.translatesAutoresizingMaskIntoConstraints = false; v.addSubview(ph)
        NSLayoutConstraint.activate([ph.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 5), ph.topAnchor.constraint(equalTo: v.topAnchor, constant: 4)])
        context.coordinator.obs = NotificationCenter.default.addObserver(forName: UIWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak v] n in
            // Back from the pad window: take the keyboard focus again if the field had it.
            guard let v, DSInput.holding, (n.object as? UIWindow) === v.window, !v.isFirstResponder else { return }
            v.becomeFirstResponder()
        }
        return v
    }
    func updateUIView(_ v: UITextView, context: Context) {
        context.coordinator.parent = self
        if v.text != text && v.markedTextRange == nil { v.text = text }
        (v.viewWithTag(77))?.isHidden = !v.text.isEmpty
        if focused && !v.isFirstResponder && v.window != nil { DispatchQueue.main.async { DSInput.holding = true; v.becomeFirstResponder() } }
    }
    func sizeThatFits(_ p: ProposedViewSize, uiView v: UITextView, context: Context) -> CGSize? {
        let w = p.width ?? 300
        let h = v.sizeThatFits(CGSize(width: w, height: .greatestFiniteMagnitude)).height
        let line = (v.font?.lineHeight ?? 20)
        v.isScrollEnabled = h > line * 5 + 8
        return CGSize(width: w, height: min(h, line * 5 + 8))
    }
    static func dismantleUIView(_ v: UITextView, coordinator c: Coord) {
        if let o = c.obs { NotificationCenter.default.removeObserver(o) }
        DSInput.holding = false
    }
    func makeCoordinator() -> Coord { Coord(self) }
    final class Coord: NSObject, UITextViewDelegate {
        var parent: DSInput; var obs: NSObjectProtocol?
        init(_ p: DSInput) { parent = p }
        func textView(_ v: UITextView, shouldChangeTextIn r: NSRange, replacementText t: String) -> Bool {
            if t == "\n" {
                if v.markedTextRange != nil { return true }   // IME: Return confirms the candidate
                parent.submit(); return false                  // focus stays here
            }
            return true
        }
        func textViewDidChange(_ v: UITextView) {
            (v.viewWithTag(77))?.isHidden = !v.text.isEmpty
            if v.markedTextRange == nil { parent.text = v.text }
            v.invalidateIntrinsicContentSize()
        }
        // Claim focus before the tap's layout pass, so no canvas grabs first responder (and the pen picker) first.
        func textViewShouldBeginEditing(_ v: UITextView) -> Bool { DSInput.holding = true; ToolSync.shared.hideAll(); return true }
        func textViewDidBeginEditing(_ v: UITextView) { DSInput.holding = true; if !parent.focused { parent.focused = true } }
        func textViewDidEndEditing(_ v: UITextView) {
            // Pad window became key: keep holding so we come back; otherwise the user moved on.
            let toPad = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.contains { $0 !== v.window && $0.isKeyWindow }
            if !toPad { DSInput.holding = false; if parent.focused { parent.focused = false } }
            if v.markedTextRange == nil { parent.text = v.text }
        }
    }
}

struct DSPromptEditor: View {
    @AppStorage("ds.systemPrompt") private var custom = ""
    @State private var text = ""
    @State private var confirmReset = false
    var body: some View {
        Form {
            Section {
                TextEditor(text: $text).font(.system(.callout, design: .monospaced)).frame(minHeight: 380)
            } footer: { Text(custom.isEmpty ? "现在用的是默认提示词。" : "现在用的是你改过的提示词。") }
            Section {
                Button("保存") { custom = text == DSClient.defaultSystemPrompt ? "" : text }
                    .disabled(text == (custom.isEmpty ? DSClient.defaultSystemPrompt : custom))
                Button("恢复默认", role: .destructive) { confirmReset = true }
            }
        }
        .navigationTitle("DeepSeek 系统提示词")
        .onAppear { text = custom.isEmpty ? DSClient.defaultSystemPrompt : custom }
        .confirmationDialog("恢复默认提示词？", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("恢复默认", role: .destructive) { custom = ""; text = DSClient.defaultSystemPrompt }
        }
    }
}

/// "3-12", "3–12", "3~12", "5", "1-3,7" → zero-based page indices within 0..<count (empty if nothing valid).
enum DSRange {
    static func parse(_ s: String, count: Int) -> [Int] {
        var out = Set<Int>()
        let norm = s.replacingOccurrences(of: "–", with: "-").replacingOccurrences(of: "—", with: "-").replacingOccurrences(of: "~", with: "-").replacingOccurrences(of: "，", with: ",").replacingOccurrences(of: "至", with: "-")
        for part in norm.split(separator: ",") {
            let b = part.split(separator: "-").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            if b.count == 1, (1...max(1, count)).contains(b[0]), b[0] <= count { out.insert(b[0] - 1) }
            else if b.count == 2 {
                let lo = max(1, min(b[0], b[1])), hi = min(count, max(b[0], b[1]))
                if lo <= hi { for i in lo...hi { out.insert(i - 1) } }
            }
        }
        return out.sorted()
    }
}

/// 特定范围: start / end page on two wheels (in a popover), stored as "a-b".
struct DSRangeWheels: View {
    @Binding var range: String
    let count: Int
    @State private var open = false
    private var cur: (Int, Int) {
        let r = DSRange.parse(range, count: count)
        return r.isEmpty ? (1, count) : (r.first! + 1, r.last! + 1)
    }
    var body: some View {
        let (a, b) = cur
        Button("第 \(a)–\(b) 页") { open = true }
            .font(.caption).buttonStyle(.bordered).controlSize(.small)
            .popover(isPresented: $open) {
                HStack(spacing: 0) {
                    Picker("从", selection: Binding(get: { a }, set: { range = "\($0)-\(max($0, b))" })) {
                        ForEach(1...max(1, count), id: \.self) { Text("第 \($0) 页").tag($0) }
                    }.pickerStyle(.wheel).frame(width: 130)
                    Text("至").foregroundStyle(.secondary)
                    Picker("到", selection: Binding(get: { b }, set: { range = "\(min(a, $0))-\($0)" })) {
                        ForEach(1...max(1, count), id: \.self) { Text("第 \($0) 页").tag($0) }
                    }.pickerStyle(.wheel).frame(width: 130)
                }
                .padding()
                .presentationCompactAdaptation(.popover)
            }
    }
}
