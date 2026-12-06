import AppKit
import CoreGraphics
import Photos
import SwiftUI
import UniformTypeIdentifiers

private let accent = Color(red: 0.10, green: 0.40, blue: 0.76)
private let matchColor = Color(red: 0.12, green: 0.83, blue: 0.49)

@MainActor final class PhotoMatchDelegate: NSObject, NSApplicationDelegate {
    var beforeExit: (() -> Void)?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) {
        beforeExit?()
        LocalDiagnostics.shared.log("application_terminate", flush: true)
        LocalDiagnostics.shared.flushPending()
    }
}

struct PhotoMatchApp: App {
    @NSApplicationDelegateAdaptor(PhotoMatchDelegate.self) private var delegate
    @StateObject private var model = SearchModel()
    var body: some Scene {
        WindowGroup {
            MainView(model: model)
                .frame(minWidth: 850, minHeight: 600)
                .tint(accent)
                .onAppear {
                    let currentModel = model
                    delegate.beforeExit = { [weak currentModel] in currentModel?.cancelForExit("application_terminate") }
                    model.handleLaunchArguments()
                }
                .onDisappear { model.cancelForExit("window_closed") }
        }
        .defaultSize(width: 1160, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("导入参考图片…") { model.chooseReference() }.keyboardShortcut("o", modifiers: .command)
                    .disabled(!model.canEditInputs)
                Button("粘贴参考图片") { model.pasteReference() }.keyboardShortcut("v", modifiers: .command)
                    .disabled(!model.canEditInputs)
                Divider()
                Button("开始搜索") { model.search() }.keyboardShortcut(.return, modifiers: .command)
                    .disabled(!model.canSearch)
                Button(model.manuallyPaused ? "继续搜索" : "暂停搜索") { model.togglePause() }.keyboardShortcut("p", modifiers: [.command, .shift])
                    .disabled(!model.isBusy || model.stopping)
                Button("停止搜索") { model.stop() }.keyboardShortcut(".", modifiers: .command)
                    .disabled(!model.isBusy || model.stopping)
                Divider()
                Button("打开运行日志目录") { model.openLogs() }
            }
        }
    }
}

struct MainView: View {
    @ObservedObject var model: SearchModel
    var body: some View {
        HStack(spacing: 0) {
            Sidebar(model: model)
                .frame(width: 322)
                .background(.regularMaterial)
            Divider()
            ResultsView(model: model)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .navigationTitle("PhotoMatch")
        .sheet(item: $model.selected) { result in
            CandidateDetail(candidate: result, reference: model.queryImage, model: model)
                .tint(accent)
        }
        .alert("PhotoMatch", isPresented: Binding(get: { model.alertMessage != nil }, set: { if !$0 { model.alertMessage = nil } })) {
            Button("好", role: .cancel) { model.alertMessage = nil }
        } message: { Text(model.alertMessage ?? "") }
    }
}

struct Sidebar: View {
    @ObservedObject var model: SearchModel
    @State private var cropMode = false
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 10) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 13).fill(accent.gradient).frame(width: 46, height: 46)
                            Image(systemName: "photo.on.rectangle.angled").font(.system(size: 22, weight: .semibold)).foregroundStyle(.white)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text("PhotoMatch").font(.system(size: 23, weight: .bold))
                            Text(SearchEngine.usesParallelScan ? "快速版" : "低负载版")
                                .font(.system(size: 11.5)).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        StepLabel(number: "1", title: "参考图片")
                        ReferencePreview(image: model.reference, crop: model.crop, cropMode: cropMode) { rect in
                            model.setCrop(rect)
                            cropMode = false
                        }
                        .frame(height: 204)
                        .overlay {
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(dropTargeted ? accent : Color.primary.opacity(0.10), lineWidth: dropTargeted ? 2.5 : 1)
                        }
                        .onDrop(of: [UTType.fileURL.identifier, UTType.image.identifier], isTargeted: $dropTargeted) {
                            model.acceptDrop($0)
                        }
                        .accessibilityLabel("参考图片预览，可拖入图片")

                        if model.reference != nil {
                            HStack(spacing: 6) {
                                Image(systemName: "photo").foregroundStyle(.secondary)
                                Text(model.referenceName).font(.caption).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 4)
                                Button { cropMode = false; model.clearReference() } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                }.buttonStyle(.plain).help("清空参考图").disabled(!model.canEditInputs)
                            }
                        }
                        HStack(spacing: 8) {
                            Button { cropMode = false; model.chooseReference() } label: {
                                Label("选择图片", systemImage: "folder").frame(maxWidth: .infinity)
                            }
                            Button { cropMode = false; model.pasteReference() } label: {
                                Label("粘贴图片", systemImage: "doc.on.clipboard").frame(maxWidth: .infinity)
                            }
                        }
                        .controlSize(.large).disabled(!model.canEditInputs)
                        if model.reference != nil {
                            HStack {
                                Button {
                                    cropMode.toggle()
                                } label: {
                                    Label(cropMode ? "取消框选" : "框选头像区域", systemImage: cropMode ? "xmark" : "crop")
                                }
                                .buttonStyle(.borderless)
                                Spacer()
                                if model.crop != nil {
                                    Button("恢复整图") { cropMode = false; model.setCrop(nil) }.buttonStyle(.borderless)
                                }
                            }.font(.caption).disabled(!model.canEditInputs)
                            Text(cropMode ? "在上方图片中拖动鼠标，框住需要搜索的区域。" : (model.crop == nil ? "截图含聊天背景或边框？先框选头像，可提高准确性。" : "当前仅使用框选区域进行搜索。"))
                                .font(.caption).foregroundStyle(cropMode ? accent : .secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text("支持拖放文件、直接粘贴截图，或选择本地图片。")
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Divider()
                    VStack(alignment: .leading, spacing: 11) {
                        StepLabel(number: "2", title: "搜索范围")
                        Picker("搜索来源", selection: $model.mode) {
                            ForEach(SourceMode.allCases) { item in Text(item.rawValue).tag(item) }
                        }
                        .pickerStyle(.segmented).labelsHidden()
                        .disabled(!model.canEditInputs)
                        .onChange(of: model.mode) { _ in model.invalidate() }
                        if model.mode == .photos {
                            Label("系统照片图库", systemImage: "photo.stack").font(.system(size: 13, weight: .medium))
                            Text("扫描 Mac 照片 App 中可访问的普通照片、实况照片静态图；不修改图库。")
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            Toggle("允许从 iCloud 下载缺失照片", isOn: $model.allowCloud)
                                .toggleStyle(.switch).controlSize(.small)
                                .font(.system(size: 12)).disabled(!model.canEditInputs)
                            Text(model.allowCloud ? "仅由系统照片服务下载所需图像，特征匹配仍在本机完成，可能较慢。" : "默认只读取本机已有图像；iCloud 中未缓存的照片可能被跳过。")
                                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        } else {
                            Button { model.chooseFolder() } label: {
                                HStack {
                                    Image(systemName: "folder")
                                    Text(model.folder?.lastPathComponent ?? "选择照片文件夹").lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.caption)
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }.controlSize(.large).disabled(!model.canEditInputs)
                            if let folder = model.folder {
                                Text(folder.path).font(.caption2).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                            }
                            Text("自动搜索子文件夹，支持常见照片格式及系统可解码的 RAW 图片。")
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Divider()
                    VStack(alignment: .leading, spacing: 7) {
                        Label(SearchEngine.usesParallelScan ? "并行扫描已启用" : "低负载保护已启用",
                              systemImage: SearchEngine.usesParallelScan ? "bolt.fill" : "leaf.fill")
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(.green)
                        Text(SearchEngine.usesParallelScan
                             ? "关闭窗口会停止搜索并退出应用。"
                             : "单路读取，限速扫描。系统繁忙时自动降速或暂停；关闭窗口会停止任务并退出应用。")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Button { model.openLogs() } label: {
                            Label("打开运行日志", systemImage: "doc.text.magnifyingglass")
                        }.buttonStyle(.borderless).font(.system(size: 12))
                        Text("只记录状态、数量、耗时和资源占用，不记录照片名称、路径或图片内容。")
                            .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Divider()
                    HStack(alignment: .top, spacing: 9) {
                        Image(systemName: "lock.shield").font(.system(size: 17)).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("隐私优先").font(.system(size: 12, weight: .semibold))
                            Text("无账号、无上传、无第三方服务。匹配特征仅暂存在内存中。").font(.caption2).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }.padding(19)
            }
            Divider()
            VStack(spacing: 8) {
                if model.isBusy {
                    HStack(spacing: 8) {
                        Button { model.togglePause() } label: {
                            Label(model.manuallyPaused ? "继续" : "暂停", systemImage: model.manuallyPaused ? "play.fill" : "pause.fill")
                                .frame(maxWidth: .infinity)
                        }.buttonStyle(.bordered).controlSize(.large).disabled(model.stopping)
                        Button { model.stop() } label: {
                            Label(model.stopping ? "停止中…" : "停止", systemImage: "stop.circle").frame(maxWidth: .infinity)
                        }.buttonStyle(.bordered).controlSize(.large).disabled(model.stopping)
                    }
                } else {
                    Button {
                        cropMode = false
                        model.search()
                    } label: {
                        Label("开始以图搜图", systemImage: "magnifyingglass").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).controlSize(.large).disabled(!model.canSearch)
                }
                Text("显示前 20 张匹配照片 · 支持原图导出").font(.caption2).foregroundStyle(.secondary)
            }.padding(17)
        }
    }
}

struct StepLabel: View {
    let number: String
    let title: String
    var body: some View {
        HStack(spacing: 8) {
            Text(number).font(.system(size: 11, weight: .bold))
                .foregroundStyle(accent).frame(width: 22, height: 22)
                .background(accent.opacity(0.11), in: RoundedRectangle(cornerRadius: 6))
            Text(title).font(.system(size: 14, weight: .semibold))
            Spacer()
        }
    }
}

func fittedRect(image: CGImage, in size: CGSize) -> CGRect {
    let scale = min(size.width / CGFloat(image.width), size.height / CGFloat(image.height))
    let w = CGFloat(image.width) * scale
    let h = CGFloat(image.height) * scale
    return CGRect(x: (size.width-w)/2, y: (size.height-h)/2, width: w, height: h)
}
func denormalized(_ rect: CGRect, in frame: CGRect) -> CGRect {
    CGRect(x: frame.minX + rect.minX * frame.width, y: frame.minY + rect.minY * frame.height,
           width: rect.width * frame.width, height: rect.height * frame.height)
}

struct ReferencePreview: View {
    let image: CGImage?
    let crop: CGRect?
    let cropMode: Bool
    var onCrop: (CGRect) -> Void
    @State private var draft: CGRect?
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor))
                if let image {
                    let frame = fittedRect(image: image, in: geometry.size)
                    Image(decorative: image, scale: 1, orientation: .up)
                        .resizable()
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: frame.midY)
                    if let region = draft ?? crop {
                        let box = denormalized(region, in: frame)
                        Path { path in path.addRect(frame); path.addRect(box) }
                            .fill(Color.black.opacity(0.42), style: FillStyle(eoFill: true))
                        Rectangle().strokeBorder(Color.yellow, lineWidth: 2)
                            .frame(width: box.width, height: box.height)
                            .position(x: box.midX, y: box.midY)
                    }
                    if cropMode {
                        Color.clear.contentShape(Rectangle())
                            .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .local)
                                .onChanged { value in draft = normalizedDrag(value, frame: frame) }
                                .onEnded { value in
                                    let region = normalizedDrag(value, frame: frame)
                                    draft = nil
                                    if region.width > 0.025, region.height > 0.025 { onCrop(region) }
                                })
                    }
                } else {
                    VStack(spacing: 11) {
                        Image(systemName: "photo.badge.plus").font(.system(size: 37, weight: .light)).foregroundStyle(.secondary)
                        Text("将参考图片拖到这里").font(.system(size: 13, weight: .medium))
                        Text("照片 · 头像 · 截图").font(.caption2).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .onChange(of: cropMode) { _ in draft = nil }
    }

    private func normalizedDrag(_ value: DragGesture.Value, frame: CGRect) -> CGRect {
        func point(_ p: CGPoint) -> CGPoint {
            CGPoint(x: min(1, max(0, (p.x-frame.minX)/max(1,frame.width))),
                    y: min(1, max(0, (p.y-frame.minY)/max(1,frame.height))))
        }
        let a = point(value.startLocation), b = point(value.location)
        return CGRect(x: min(a.x,b.x), y: min(a.y,b.y), width: abs(a.x-b.x), height: abs(a.y-b.y))
    }
}

struct ResultsView: View {
    @ObservedObject var model: SearchModel
    private var snapshot: SearchSnapshot { model.snapshot }
    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("匹配结果").font(.system(size: 25, weight: .bold))
                        Text("按相似程度排序 · 点击照片可查看匹配区域和导出")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.hasSearched {
                        Text(statusBadge)
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(badgeColor.opacity(0.13), in: Capsule())
                            .foregroundStyle(badgeColor)
                    }
                }
                if model.hasSearched { progressArea }
            }.padding(22)
            Divider()
            if snapshot.candidates.isEmpty {
                emptyView
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 194, maximum: 285), spacing: 13)], alignment: .leading, spacing: 13) {
                        ForEach(Array(snapshot.candidates.enumerated()), id: \.element.id) { index, candidate in
                            ResultCard(candidate: candidate, rank: index + 1) { model.selected = candidate }
                        }
                    }.padding(20)
                }
            }
            Divider()
            HStack(spacing: 8) {
                Image(systemName: "info.circle").foregroundStyle(.secondary)
                Text("相似指数用于排序，并不是原图命中的概率。绿色框是算法找到的最相似区域。")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer(minLength: 1)
                if !snapshot.candidates.isEmpty { Text("最多显示 20 张").font(.caption2).foregroundStyle(.secondary) }
            }.padding(.horizontal, 18).padding(.vertical, 11)
        }
    }

    private var statusBadge: String {
        if model.stopping { return "停止中" }
        if model.isBusy && model.manuallyPaused { return "已暂停" }
        if model.isBusy && snapshot.pace.level == .paused { return "自动暂停" }
        if model.isBusy && snapshot.pace.level == .slow { return "已降速" }
        switch snapshot.phase {
        case .preparing: return "准备中"
        case .scanning: return "全库初筛"
        case .refining: return "精细比对"
        case .completed: return "已完成"
        case .stopped: return "已停止"
        case .failed: return "需要处理"
        }
    }
    private var badgeColor: Color {
        if snapshot.pace.level == .paused || snapshot.pace.level == .slow || snapshot.pace.level == .stopped { return .orange }
        switch snapshot.phase {
        case .completed: return .green
        case .failed: return .orange
        case .stopped: return .secondary
        default: return accent
        }
    }
    @ViewBuilder private var progressArea: some View {
        VStack(alignment: .leading, spacing: 7) {
            if model.isBusy {
                if snapshot.phase == .preparing {
                    if !model.manuallyPaused && snapshot.pace.level != .paused { ProgressView().progressViewStyle(.linear) }
                } else {
                    let detail = snapshot.phase == .refining
                    let done = detail ? snapshot.detailProcessed : snapshot.processed
                    let total = detail ? snapshot.detailTotal : snapshot.total
                    ProgressView(value: Double(done), total: Double(max(1, total))).progressViewStyle(.linear)
                }
            }
            HStack(spacing: 6) {
                switch snapshot.phase {
                case .preparing: Text(snapshot.message ?? "读取搜索范围…")
                case .scanning: Text("已扫描 \(snapshot.processed.formatted()) / \(snapshot.total.formatted()) 张")
                case .refining: Text("精选候选精比 \(snapshot.detailProcessed) / \(snapshot.detailTotal) · 全部已扫描 \(snapshot.processed.formatted()) 张")
                case .completed: Text("已完成 \(snapshot.compared.formatted()) 张照片的比对（共 \(snapshot.total.formatted()) 张）")
                case .stopped: Text(snapshot.message ?? "已停止 · 保留当前候选照片")
                case .failed: Text(snapshot.message ?? "无法完成搜索")
                }
                Spacer(minLength: 4)
                if model.stopping { Text("正在安全结束任务…") }
            }.font(.caption).foregroundStyle(.secondary)
            if let message = snapshot.pace.message {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: snapshot.pace.level == .slow ? "tortoise" : "pause.circle.fill")
                        .foregroundStyle(.orange)
                    Text(message).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            }
            if let resource = snapshot.resources, model.isBusy {
                HStack(spacing: 12) {
                    Label("负载 " + (resource.load.map { String(format: "%.1f", $0) } ?? "—"), systemImage: "gauge.medium")
                    Label("内存 " + (resource.footprintMiB.map { String(format: "%.0f MB", $0) } ?? "—"), systemImage: "memorychip")
                    Label("单路扫描", systemImage: "leaf")
                }.font(.caption2).foregroundStyle(.secondary)
            }
            if snapshot.cloudSkipped > 0 || snapshot.otherSkipped > 0 {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                    Text("跳过 \(snapshot.cloudSkipped.formatted()) 张 iCloud 图像、\(snapshot.otherSkipped.formatted()) 张不可读或超时图像。\(snapshot.cloudSkipped > 0 && !model.allowCloud ? "可允许 iCloud 下载后重试。" : "")")
                        .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
    private var emptyView: some View {
        VStack(spacing: 15) {
            Spacer()
            ZStack {
                RoundedRectangle(cornerRadius: 24).fill(accent.opacity(0.09)).frame(width: 95, height: 95)
                Image(systemName: emptySymbol).font(.system(size: 40, weight: .light)).foregroundStyle(accent)
            }
            Text(emptyTitle).font(.title2.weight(.semibold))
            Text(emptySubtitle).font(.system(size: 13)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).frame(maxWidth: 420)
            if snapshot.phase == .failed && model.mode == .photos {
                Button("打开照片隐私设置") { model.openPrivacySettings() }.controlSize(.large)
            } else if !model.hasSearched && model.reference == nil {
                Button("导入参考图片") { model.chooseReference() }.buttonStyle(.borderedProminent).controlSize(.large)
            }
            Spacer()
        }.frame(maxWidth: .infinity, maxHeight: .infinity).padding(28)
    }
    private var emptySymbol: String {
        if snapshot.phase == .failed { return "lock.trianglebadge.exclamationmark" }
        if model.isBusy { return "photo.stack" }
        if model.hasSearched { return "photo.badge.magnifyingglass" }
        return "photo.stack"
    }
    private var emptyTitle: String {
        if model.isBusy && (model.manuallyPaused || snapshot.pace.level == .paused) { return "搜索已暂停" }
        if model.isBusy { return "正在寻找相似照片" }
        if snapshot.phase == .failed { return "暂时无法搜索" }
        if model.hasSearched { return "尚未找到可比较的照片" }
        return model.reference == nil ? "从一张参考图开始" : "准备好，开始搜索吧"
    }
    private var emptySubtitle: String {
        if let message = snapshot.pace.message, model.isBusy { return message }
        if model.isBusy { return "为避免影响电脑运行，正在以较低速度逐张比较。候选照片将在扫描期间陆续出现。" }
        if snapshot.phase == .failed { return snapshot.message ?? "检查图像和图库访问权限后重试。" }
        if model.hasSearched { return "检查所选图库或文件夹是否包含可读取的照片，以及 iCloud 图像是否已下载。" }
        return "从照片图库中找回头像原图。不需要记住拍摄日期、地点或文件名，所有比对均在本机进行。"
    }
}

struct MatchingPreview: View {
    let image: CGImage
    let rect: CGRect
    let overlay: Bool
    var body: some View {
        GeometryReader { geometry in
            let frame = fittedRect(image: image, in: geometry.size)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor))
                Image(decorative: image, scale: 1, orientation: .up)
                    .resizable()
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)
                if overlay {
                    let box = denormalized(rect, in: frame)
                    Rectangle().strokeBorder(Color.black.opacity(0.65), lineWidth: 3.5)
                        .frame(width: box.width, height: box.height).position(x: box.midX, y: box.midY)
                    Rectangle().strokeBorder(matchColor, lineWidth: 1.8)
                        .frame(width: box.width, height: box.height).position(x: box.midX, y: box.midY)
                }
            }.clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }
}

struct ResultCard: View {
    let candidate: Candidate
    let rank: Int
    let onSelect: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .topLeading) {
                    MatchingPreview(image: candidate.thumb, rect: candidate.match.rect, overlay: true)
                        .frame(height: 164)
                    Text("#\(rank)").font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .background(Color.black.opacity(0.68), in: Capsule())
                        .padding(7)
                }
                HStack(alignment: .firstTextBaseline) {
                    Text(candidate.similarity.formatted(.number.precision(.fractionLength(1))))
                        .font(.system(size: 21, weight: .semibold, design: .rounded)).monospacedDigit()
                        .foregroundStyle(candidate.similarity >= 90 ? Color.green : accent)
                    Text("相似指数").font(.caption2).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    if candidate.refined {
                        Image(systemName: "checkmark.seal.fill").font(.caption).foregroundStyle(.green)
                            .help(candidate.usedHighResolution ? "已精细比对" : "已用可用缩略图精细比对")
                    }
                }
                Text(candidate.name).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                HStack {
                    Text(candidate.date?.formatted(date: .abbreviated, time: .omitted) ?? "日期未知")
                    Spacer(minLength: 2)
                    Text("\(candidate.pixelWidth) × \(candidate.pixelHeight)")
                }.font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(9)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(hover ? accent.opacity(0.7) : Color.primary.opacity(0.09), lineWidth: hover ? 1.6 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain).onHover { hover = $0 }
        .accessibilityLabel("第 \(rank) 张，\(candidate.name)，相似指数 \(candidate.similarity.formatted(.number.precision(.fractionLength(1))))")
    }
}

struct CandidateDetail: View {
    let candidate: Candidate
    let reference: CGImage?
    @ObservedObject var model: SearchModel
    private var allowCloud: Bool { model.allowCloud }
    @Environment(\.dismiss) private var dismiss
    @State private var highResolution: CGImage?
    @State private var showBox = true
    @State private var loading = false
    @State private var previewMessage: String?
    @State private var exporting = false
    @State private var exportMessage: String?
    @State private var exportedURL: URL?
    @State private var detailToken = CancelFlag()
    @State private var revealing = false
    @State private var revealError: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("候选照片详情").font(.title2.bold())
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            Divider()
            ScrollView {
                detailContent
                    .padding(24)
            }
            Divider()
            actions
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
        }
        .frame(width: 760)
        .frame(minHeight: 340, idealHeight: 560, maxHeight: 600)
        .onDisappear { detailToken.cancel() }
        .alert("无法在照片 App 中定位", isPresented: Binding(get: { revealError != nil }, set: { if !$0 { revealError = nil } })) {
            Button("好", role: .cancel) { revealError = nil }
        } message: { Text(revealError ?? "") }
        .alert("原图导出", isPresented: Binding(get: { exportMessage != nil }, set: { if !$0 { exportMessage = nil } })) {
            if let url = exportedURL { Button("在 Finder 显示") { NSWorkspace.shared.activateFileViewerSelecting([url]); exportMessage = nil } }
            Button("好", role: .cancel) { exportMessage = nil }
        } message: { Text(exportMessage ?? "") }
    }

    private var detailContent: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 10) {
                    MatchingPreview(image: highResolution ?? candidate.thumb, rect: candidate.match.rect, overlay: showBox)
                        .frame(height: 320)
                    HStack {
                        Toggle("显示匹配区域", isOn: $showBox).toggleStyle(.checkbox)
                        Spacer()
                        if loading { ProgressView().controlSize(.small); Text("加载清晰预览…").font(.caption2).foregroundStyle(.secondary) }
                        else if highResolution == nil {
                            Button("加载清晰预览") { requestPreview() }.controlSize(.small)
                                .disabled(model.isBusy || model.isAuxiliaryBusy)
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 10) {
                    Text("参考图片").font(.headline)
                    if let reference {
                        Image(decorative: reference, scale: 1, orientation: .up)
                            .resizable().aspectRatio(contentMode: .fit).frame(maxWidth: .infinity, maxHeight: 145)
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                    }
                    Text("原图中的匹配区域").font(.headline)
                    if let crop = ImageFiles.crop(highResolution ?? candidate.thumb, normalized: candidate.match.rect) {
                        Image(decorative: crop, scale: 1, orientation: .up)
                            .resizable().aspectRatio(contentMode: .fit).frame(maxWidth: .infinity, maxHeight: 145)
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                    }
                    Text("相似指数 \(candidate.similarity.formatted(.number.precision(.fractionLength(1)))) / 100")
                        .font(.headline).foregroundStyle(accent)
                }.frame(width: 190)
            }
            Grid(alignment: .leading, horizontalSpacing: 15, verticalSpacing: 7) {
                GridRow { Text("原文件").foregroundStyle(.secondary); Text(candidate.name).textSelection(.enabled).lineLimit(2) }
                GridRow { Text("照片尺寸").foregroundStyle(.secondary); Text("\(candidate.pixelWidth) × \(candidate.pixelHeight)") }
                GridRow { Text("日期").foregroundStyle(.secondary); Text(candidate.date?.formatted(date: .abbreviated, time: .shortened) ?? "未知") }
                GridRow { Text("匹配阶段").foregroundStyle(.secondary); Text(candidate.refined ? (candidate.usedHighResolution ? "精细比较" : "精细比较（使用可用图像）") : "初步匹配") }
            }.font(.system(size: 12))
            if model.isBusy {
                HStack {
                    Label("搜索期间不额外读取高清照片；停止后即可查看清晰预览或导出。", systemImage: "leaf")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("停止搜索") { model.stop() }.controlSize(.small).disabled(model.stopping)
                }
            } else if let previewMessage {
                Text(previewMessage).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var actions: some View {
        HStack {
            switch candidate.item {
            case .file(let url):
                Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            case .photo(let asset):
                Button(revealing ? "正在定位…" : "在照片 App 中定位") {
                    revealing = true
                    let identifier = asset.localIdentifier
                    Task { @MainActor in
                        defer { revealing = false }
                        do { try await PhotosLocator.reveal(identifier) }
                        catch { revealError = error.localizedDescription }
                    }
                }
                .disabled(revealing)
            }
            Spacer()
            if exporting { ProgressView().controlSize(.small) }
            Button {
                guard model.beginAuxiliary("export") else { return }
                exportedURL = nil
                exporting = true
                let started = OriginalExporter.chooseDestination(for: candidate, allowCloud: allowCloud) { result in
                    exporting = false
                    if case .success = result { model.endAuxiliary("export", success: true) }
                    else { model.endAuxiliary("export", success: false) }
                    switch result {
                    case .success(let url): exportedURL = url; exportMessage = "已导出原始文件：\(url.lastPathComponent)"
                    case .failure(let error): exportMessage = "导出未完成：\(error.localizedDescription)\(allowCloud ? "" : "\n如果照片仅存于 iCloud，请在搜索界面允许 iCloud 下载后重试。")"
                    }
                }
                if !started { exporting = false; model.endAuxiliary("export", success: false) }
            } label: {
                Label(exporting ? "正在导出…" : "导出原图…", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .disabled(exporting || model.isBusy || model.isAuxiliaryBusy)
        }
    }
    private func requestPreview() {
        guard model.beginAuxiliary("preview") else { return }
        loading = true
        previewMessage = nil
        let token = CancelFlag()
        detailToken = token
        let cloud = allowCloud
        let item = candidate.item
        DispatchQueue.global(qos: .utility).async {
            let guardMonitor = ResourceMonitor(logger: LocalDiagnostics.shared, onCritical: { token.cancel() })
            let resource = guardMonitor.sample()
            let decision = SafetyRules.decide(resource, previous: .normal)
            var image: CGImage?
            var message: String?
            if decision.level == .paused || decision.level == .stopped {
                message = "系统目前较忙，请稍后再加载清晰预览。"
                LocalDiagnostics.shared.log("preview_deferred reason=\(decision.reason)", flush: true)
            } else if case .image(let payload) = item.load(maxSide: 1024, cloud: cloud, token: token, quality: .detail) {
                image = payload.image
            } else {
                message = "暂时无法读取清晰预览，仍可查看现有缩略图。"
            }
            DispatchQueue.main.async {
                model.endAuxiliary("preview", success: image != nil && !token.isCancelled)
                if !token.isCancelled {
                    highResolution = image
                    previewMessage = message
                    loading = false
                }
            }
        }
    }

}
