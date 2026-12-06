import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers
import Perception

// MARK: - iOS 15 兼容层
// 新系统上直接调用原生 API（外观、行为与原来一样）；iOS 15 退回到最接近的实现。

// MARK: onChange（两参数版本，iOS 17）

private struct CWOnChangeModifier<V: Equatable>: ViewModifier {
    let value: V
    let initial: Bool
    let action: (V, V) -> Void
    @State private var previous: V?

    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.onChange(of: value, initial: initial) { old, new in action(old, new) }
        } else {
            content
                .onAppear {
                    if previous == nil { previous = value }
                    if initial { action(value, value) }
                }
                .onChange(of: value) { new in
                    let old = previous ?? new
                    previous = new
                    action(old, new)
                }
        }
    }
}

extension View {
    func cwOnChange<V: Equatable>(of value: V, initial: Bool = false, _ action: @escaping (V, V) -> Void) -> some View {
        modifier(CWOnChangeModifier(value: value, initial: initial, action: action))
    }

    func cwOnChange<V: Equatable>(of value: V, initial: Bool = false, _ action: @escaping () -> Void) -> some View {
        modifier(CWOnChangeModifier(value: value, initial: initial, action: { _, _ in action() }))
    }
}

// MARK: - Navigation

/// iOS 15 路由入栈：由 RouteStack 注入，CWLink 调用。
private struct CWPushKey: EnvironmentKey { static let defaultValue: ((Route) -> Void)? = nil }
extension EnvironmentValues {
    var cwPush: ((Route) -> Void)? {
        get { self[CWPushKey.self] }
        set { self[CWPushKey.self] = newValue }
    }
}

/// NavigationStack(path:) + navigationDestination(for: Route.self)。
/// iOS 15：NavigationView（或分栏的 detail 列里直接挂链接链）+ 隐藏的 NavigationLink 模拟路径栈。
struct RouteStack<Root: View, Destination: View>: View {
    @Binding var path: [Route]
    /// iOS 15 分栏 detail 列里：外层 NavigationView 已存在，不再套一层。
    var embedded = false
    let root: Root
    let destination: (Route) -> Destination

    init(path: Binding<[Route]>, embedded: Bool = false, @ViewBuilder root: () -> Root, @ViewBuilder destination: @escaping (Route) -> Destination) {
        self._path = path
        self.embedded = embedded
        self.root = root()
        self.destination = destination
    }

    var body: some View {
        if #available(iOS 16.0, *) {
            NavigationStack(path: $path) {
                root.navigationDestination(for: Route.self) { destination($0) }
            }
        } else if embedded {
            legacyRoot
        } else {
            NavigationView { legacyRoot }
                .navigationViewStyle(.stack)
        }
    }

    private var legacyRoot: some View {
        root
            .background(link(at: 0))
            .environment(\.cwPush, { r in path.append(r) })
    }

    private func link(at index: Int) -> AnyView {
        let isActive = Binding<Bool>(
            get: { path.count > index },
            set: { active in
                if !active, path.count > index { path.removeLast(path.count - index) }
            }
        )
        return AnyView(
            NavigationLink(isActive: isActive) {
                if index < path.count {
                    destination(path[index])
                        .background(link(at: index + 1))
                        .environment(\.cwPush, { r in path.append(r) })
                }
            } label: { EmptyView() }
            .hidden()
        )
    }
}

/// NavigationLink(value: Route)。iOS 15：按钮把路由推入当前 RouteStack。
struct CWLink<Label: View>: View {
    let value: Route?
    let label: Label
    @Environment(\.cwPush) private var push

    init(value: Route?, @ViewBuilder label: () -> Label) {
        self.value = value
        self.label = label()
    }

    init(_ title: String, value: Route?) where Label == Text {
        self.value = value
        self.label = Text(title)
    }

    var body: some View {
        if #available(iOS 16.0, *) {
            NavigationLink(value: value) { label }
        } else {
            Button { if let value { push?(value) } } label: {
                HStack(spacing: 0) {
                    label
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(CWLinkStyle())
        }
    }
}

private struct CWLinkStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.6 : 1)
    }
}

/// 不带路径的 NavigationStack。
struct CWNavigationStack<Content: View>: View {
    let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }

    var body: some View {
        if #available(iOS 16.0, *) {
            NavigationStack { content }
        } else {
            NavigationView { content }.navigationViewStyle(.stack)
        }
    }
}

extension View {
    /// navigationDestination(item:)（iOS 17）。
    @ViewBuilder
    func cwNavigationDestination<Item: Hashable, D: View>(item: Binding<Item?>, @ViewBuilder destination: @escaping (Item) -> D) -> some View {
        if #available(iOS 17.0, *) {
            self.navigationDestination(item: item, destination: destination)
        } else {
            self.background(
                NavigationLink(
                    isActive: Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
                ) {
                    if let value = item.wrappedValue { destination(value) }
                } label: { EmptyView() }
                .hidden()
            )
        }
    }

    /// navigationDestination(isPresented:)（iOS 16）。
    @ViewBuilder
    func cwNavigationDestination<D: View>(isPresented: Binding<Bool>, @ViewBuilder destination: @escaping () -> D) -> some View {
        if #available(iOS 16.0, *) {
            self.navigationDestination(isPresented: isPresented, destination: destination)
        } else {
            self.background(
                NavigationLink(isActive: isPresented) { destination() } label: { EmptyView() }.hidden()
            )
        }
    }

    @ViewBuilder
    func cwToolbarBackgroundVisible() -> some View {
        if #available(iOS 16.0, *) {
            self.toolbarBackground(.visible, for: .navigationBar)
        } else {
            self
        }
    }

    @ViewBuilder
    func cwToolbarBackground(_ color: Color) -> some View {
        if #available(iOS 16.0, *) {
            self.toolbarBackground(color, for: .navigationBar)
        } else {
            self
        }
    }
}

// MARK: - Scroll / presentation

extension View {
    @ViewBuilder
    func cwScrollContentBackgroundHidden() -> some View {
        if #available(iOS 16.0, *) {
            self.scrollContentBackground(.hidden)
        } else {
            self
        }
    }

    @ViewBuilder
    func cwScrollDismissesKeyboardInteractively() -> some View {
        if #available(iOS 16.0, *) {
            self.scrollDismissesKeyboard(.interactively)
        } else {
            self
        }
    }

    @ViewBuilder
    func cwScrollBounceBasedOnSize(horizontal: Bool = false) -> some View {
        if #available(iOS 16.4, *) {
            if horizontal { self.scrollBounceBehavior(.basedOnSize, axes: .horizontal) } else { self.scrollBounceBehavior(.basedOnSize) }
        } else {
            self
        }
    }

    @ViewBuilder
    func cwPresentationDetentsMediumLarge(interactUpToMedium: Bool = false) -> some View {
        if #available(iOS 16.4, *) {
            if interactUpToMedium {
                self.presentationDetents([.medium, .large]).presentationBackgroundInteraction(.enabled(upThrough: .medium))
            } else {
                self.presentationDetents([.medium, .large])
            }
        } else if #available(iOS 16.0, *) {
            self.presentationDetents([.medium, .large])
        } else {
            self
        }
    }

    @ViewBuilder
    func cwPresentationPopoverOnCompact() -> some View {
        if #available(iOS 16.4, *) {
            self.presentationCompactAdaptation(.popover)
        } else {
            self
        }
    }

    @ViewBuilder
    func cwPresentationBackground<S: ShapeStyle>(_ style: S) -> some View {
        if #available(iOS 16.4, *) {
            self.presentationBackground(style)
        } else {
            self
        }
    }
}

// MARK: - Keyboard / focus / feedback / misc

extension View {
    @ViewBuilder
    func cwFocusable() -> some View {
        if #available(iOS 17.0, *) {
            self.focusable()
        } else {
            self
        }
    }

    @ViewBuilder
    func cwFocusEffectDisabled() -> some View {
        if #available(iOS 17.0, *) {
            self.focusEffectDisabled()
        } else {
            self
        }
    }

    /// onKeyPress（iOS 17）。iOS 15 用不了硬件方向键，这里什么都不做。
    @ViewBuilder
    func cwOnArrowKey(_ key: CWArrowKey, _ action: @escaping () -> Bool) -> some View {
        if #available(iOS 17.0, *) {
            self.onKeyPress(key.native) { action() ? .handled : .ignored }
        } else {
            self
        }
    }

    @ViewBuilder
    func cwSelectionFeedback<T: Equatable>(trigger: T) -> some View {
        if #available(iOS 17.0, *) {
            self.sensoryFeedback(.selection, trigger: trigger)
        } else {
            self.cwOnChange(of: trigger) { UISelectionFeedbackGenerator().selectionChanged() }
        }
    }

    @ViewBuilder
    func cwSelectionDisabled() -> some View {
        if #available(iOS 17.0, *) {
            self.selectionDisabled()
        } else {
            self
        }
    }

    @ViewBuilder
    func cwContentTransitionOpacity() -> some View {
        if #available(iOS 16.0, *) {
            self.contentTransition(.opacity)
        } else {
            self
        }
    }

    @ViewBuilder
    func cwSymbolReplaceTransition() -> some View {
        if #available(iOS 17.0, *) {
            self.contentTransition(.symbolEffect(.replace))
        } else {
            self
        }
    }

    @ViewBuilder
    func cwCircleButtonBorder() -> some View {
        if #available(iOS 17.0, *) {
            self.buttonBorderShape(.circle)
        } else {
            self.buttonBorderShape(.capsule)
        }
    }

    @ViewBuilder
    func cwFontWeight(_ weight: Font.Weight?) -> some View {
        if #available(iOS 16.0, *) {
            self.fontWeight(weight)
        } else {
            self
        }
    }

    @ViewBuilder
    func cwBold(_ active: Bool = true) -> some View {
        if #available(iOS 16.0, *) {
            self.bold(active)
        } else {
            self
        }
    }

    @ViewBuilder
    func cwMonospaced() -> some View {
        if #available(iOS 16.4, *) {
            self.monospaced()
        } else {
            self
        }
    }

    @ViewBuilder
    func cwLineLimit(_ range: ClosedRange<Int>) -> some View {
        if #available(iOS 16.0, *) {
            self.lineLimit(range)
        } else {
            self.lineLimit(range.upperBound)
        }
    }

    @ViewBuilder
    func cwLineLimit(atLeast n: Int) -> some View {
        if #available(iOS 16.0, *) {
            self.lineLimit(n...)
        } else {
            self.lineLimit(nil)
        }
    }

    /// draggable(String)（iOS 16）。
    @ViewBuilder
    func cwDraggable(_ id: String) -> some View {
        if #available(iOS 16.0, *) {
            self.draggable(id)
        } else {
            self.onDrag { NSItemProvider(object: id as NSString) }
        }
    }

    /// dropDestination(for: String.self)（iOS 16）。
    @ViewBuilder
    func cwDropStrings(_ action: @escaping ([String]) -> Bool) -> some View {
        if #available(iOS 16.0, *) {
            self.dropDestination(for: String.self) { ids, _ in action(ids) }
        } else {
            self.onDrop(of: [UTType.plainText.identifier, UTType.utf8PlainText.identifier], isTargeted: nil) { providers in
                let group = DispatchGroup()
                var ids: [String] = []
                for p in providers where p.canLoadObject(ofClass: NSString.self) {
                    group.enter()
                    _ = p.loadObject(ofClass: NSString.self) { obj, _ in
                        if let s = obj as? String { DispatchQueue.main.async { ids.append(s) } }
                        group.leave()
                    }
                }
                group.notify(queue: .main) { _ = action(ids) }
                return !providers.isEmpty
            }
        }
    }
}

enum CWArrowKey {
    case left, right, up, down
    @available(iOS 17.0, *)
    var native: KeyEquivalent {
        switch self {
        case .left: return .leftArrow
        case .right: return .rightArrow
        case .up: return .upArrow
        case .down: return .downArrow
        }
    }
}

// MARK: - Styles / animation

extension Color {
    /// Color.gradient（iOS 16）；iOS 15 用纯色。
    var cwGradient: AnyShapeStyle {
        if #available(iOS 16.0, *) { return AnyShapeStyle(self.gradient) }
        return AnyShapeStyle(self)
    }
}

extension Animation {
    static func cwSmooth(duration: Double = 0.5) -> Animation {
        if #available(iOS 17.0, *) { return .smooth(duration: duration) }
        return .easeInOut(duration: duration)
    }
    static var cwSnappy: Animation {
        if #available(iOS 17.0, *) { return .snappy }
        return .spring(response: 0.3, dampingFraction: 0.85)
    }
}

extension UIHoverGestureRecognizer {
    /// zOffset（iPadOS 16.1，Apple Pencil 悬停高度）；更早的系统当作 0。
    var cwZOffset: CGFloat {
        if #available(iOS 16.1, *) { return zOffset }
        return 0
    }
}

// MARK: - ContentUnavailableView（iOS 17）
// 同名类型遮住 SwiftUI 的版本：iOS 17+ 仍用系统原生视图，iOS 15/16 用相似的居中布局。

struct ContentUnavailableView<Label: View, Description: View, Actions: View>: View {
    let label: Label
    let description: Description
    let actions: Actions

    init(@ViewBuilder label: () -> Label, @ViewBuilder description: () -> Description = { EmptyView() }, @ViewBuilder actions: () -> Actions = { EmptyView() }) {
        self.label = label()
        self.description = description()
        self.actions = actions()
    }

    var body: some View {
        if #available(iOS 17.0, *) {
            SwiftUI.ContentUnavailableView { label } description: { description } actions: { actions }
        } else {
            VStack(spacing: 12) {
                label
                    .labelStyle(CWUnavailableLabelStyle())
                description
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                actions
                    .padding(.top, 4)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

extension ContentUnavailableView where Label == SwiftUI.Label<Text, Image>, Description == Text?, Actions == EmptyView {
    init(_ title: String, systemImage: String, description: Text? = nil) {
        self.init(label: { SwiftUI.Label(title, systemImage: systemImage) }, description: { description }, actions: { EmptyView() })
    }
}

private struct CWUnavailableLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(spacing: 10) {
            configuration.icon
                .font(.system(size: 44))
                .foregroundColor(.secondary)
            configuration.title
                .font(.title2.bold())
                .multilineTextAlignment(.center)
        }
    }
}

// MARK: - LabeledContent（iOS 16）

struct LabeledContent<Label: View, Content: View>: View {
    let label: Label
    let content: Content

    init(@ViewBuilder content: () -> Content, @ViewBuilder label: () -> Label) {
        self.content = content()
        self.label = label()
    }

    var body: some View {
        if #available(iOS 16.0, *) {
            SwiftUI.LabeledContent { content } label: { label }
        } else {
            HStack {
                label
                Spacer(minLength: 12)
                content
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.trailing)
            }
        }
    }
}

extension LabeledContent where Label == Text {
    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.init(content: content, label: { Text(title) })
    }
}

extension LabeledContent where Label == Text, Content == Text {
    init<S: StringProtocol>(_ title: String, value: S) {
        self.init(content: { Text(value) }, label: { Text(title) })
    }
}

// MARK: - Photo picker（PHPicker：与 PhotosPicker 是同一个系统相册界面）

struct CWPhotoPicker: UIViewControllerRepresentable {
    var limit: Int = 1
    let onPick: ([Data]) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = limit
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: CWPhotoPicker
        init(_ parent: CWPhotoPicker) { self.parent = parent }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            parent.dismiss()
            let onPick = parent.onPick
            guard !results.isEmpty else { onPick([]); return }
            var out = [Data?](repeating: nil, count: results.count)
            let group = DispatchGroup()
            for (i, r) in results.enumerated() {
                group.enter()
                r.itemProvider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    DispatchQueue.main.async { out[i] = data; group.leave() }
                }
            }
            group.notify(queue: .main) { onPick(out.compactMap { $0 }) }
        }
    }
}

extension View {
    /// photosPicker(isPresented:selection:matching: .images) 的替代：直接回传图片数据。
    func cwPhotoPicker(isPresented: Binding<Bool>, limit: Int = 0, onPick: @escaping ([Data]) -> Void) -> some View {
        sheet(isPresented: isPresented) {
            CWPhotoPicker(limit: limit, onPick: onPick).ignoresSafeArea()
        }
    }
}

// MARK: - AnyLayout（iOS 16）

struct CWStackLayout<Content: View>: View {
    let vertical: Bool
    let spacing: CGFloat
    let content: Content

    init(vertical: Bool, spacing: CGFloat, @ViewBuilder content: () -> Content) {
        self.vertical = vertical
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        if #available(iOS 16.0, *) {
            let layout = vertical ? AnyLayout(VStackLayout(spacing: spacing)) : AnyLayout(HStackLayout(spacing: spacing))
            layout { content }
        } else if vertical {
            VStack(spacing: spacing) { content }
        } else {
            HStack(spacing: spacing) { content }
        }
    }
}

// MARK: - TextField(axis: .vertical)（iOS 16）

struct CWExpandingField: View {
    let title: String
    @Binding var text: String
    var lines: ClosedRange<Int>? = nil
    var minLines: Int = 1

    init(_ title: String, text: Binding<String>, lines: ClosedRange<Int>) {
        self.title = title
        self._text = text
        self.lines = lines
        self.minLines = lines.lowerBound
    }

    init(_ title: String, text: Binding<String>, minLines: Int) {
        self.title = title
        self._text = text
        self.minLines = minLines
    }

    var body: some View {
        if #available(iOS 16.0, *) {
            if let lines {
                TextField(title, text: $text, axis: .vertical).lineLimit(lines)
            } else {
                TextField(title, text: $text, axis: .vertical).lineLimit(minLines...)
            }
        } else {
            // iOS 15：多行编辑用 TextEditor，空的时候显示占位文字。
            ZStack(alignment: .topLeading) {
                if text.isEmpty {
                    Text(title).foregroundColor(Color(.placeholderText)).padding(.top, 8).padding(.leading, 4)
                }
                TextEditor(text: $text)
                    .frame(minHeight: CGFloat(max(1, minLines)) * 22 + 12, maxHeight: lines.map { CGFloat($0.upperBound) * 22 + 12 })
            }
        }
    }
}

// MARK: - Grid / GridRow（iOS 16）
// 同名遮住：iOS 16+ 仍是系统 Grid；iOS 15 退回 VStack + HStack（列不再严格对齐）。

private struct CWGridSpacingKey: EnvironmentKey { static let defaultValue: CGFloat? = nil }
extension EnvironmentValues {
    fileprivate var cwGridHSpacing: CGFloat? {
        get { self[CWGridSpacingKey.self] }
        set { self[CWGridSpacingKey.self] = newValue }
    }
}

struct Grid<Content: View>: View {
    let alignment: HorizontalAlignment
    let horizontalSpacing: CGFloat?
    let verticalSpacing: CGFloat?
    let content: Content

    init(alignment: HorizontalAlignment = .center, horizontalSpacing: CGFloat? = nil, verticalSpacing: CGFloat? = nil, @ViewBuilder content: () -> Content) {
        self.alignment = alignment
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
        self.content = content()
    }

    var body: some View {
        if #available(iOS 16.0, *) {
            SwiftUI.Grid(alignment: Alignment(horizontal: alignment, vertical: .center), horizontalSpacing: horizontalSpacing, verticalSpacing: verticalSpacing) { content }
        } else {
            VStack(alignment: alignment, spacing: verticalSpacing) { content }
                .environment(\.cwGridHSpacing, horizontalSpacing)
        }
    }
}

struct GridRow<Content: View>: View {
    let content: Content
    @Environment(\.cwGridHSpacing) private var spacing

    init(@ViewBuilder content: () -> Content) { self.content = content() }

    var body: some View {
        if #available(iOS 16.0, *) {
            SwiftUI.GridRow { content }
        } else {
            HStack(spacing: spacing) { content }
        }
    }
}

extension View {
    @ViewBuilder
    func cwGridColumnAlignment(_ a: HorizontalAlignment) -> some View {
        if #available(iOS 16.0, *) {
            self.gridColumnAlignment(a)
        } else {
            self
        }
    }
}

// MARK: - ViewThatFits（iOS 16），同名遮住
// 本项目里都是“宽版 / 窄版”两个备选；iOS 15 固定用窄版（不会被截断）。

struct ViewThatFits<Wide: View, Compact: View>: View {
    let axes: Axis.Set
    let wide: Wide
    let compact: Compact

    init(in axes: Axis.Set = [.horizontal, .vertical], @ViewBuilder content: () -> TupleView<(Wide, Compact)>) {
        self.axes = axes
        let pair = content().value
        self.wide = pair.0
        self.compact = pair.1
    }

    var body: some View {
        if #available(iOS 16.0, *) {
            SwiftUI.ViewThatFits(in: axes) {
                wide
                compact
            }
        } else {
            compact
        }
    }
}

extension ToolbarItemPlacement {
    /// .secondaryAction（iOS 16）；iOS 15 放在导航栏右侧。
    static var cwSecondaryAction: ToolbarItemPlacement {
        if #available(iOS 16.0, *) { return .secondaryAction }
        return .navigationBarTrailing
    }
}
