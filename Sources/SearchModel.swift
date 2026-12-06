import AppKit
import CoreGraphics
import Foundation
@preconcurrency import Photos
import SwiftUI
import UniformTypeIdentifiers

enum SourceMode: String, CaseIterable, Identifiable {
    case photos = "照片 App"
    case folder = "本地文件夹"
    var id: Self { self }
}
@MainActor final class SearchModel: ObservableObject {
    @Published private(set) var reference: CGImage?
    @Published private(set) var referenceName = ""
    @Published private(set) var crop: CGRect?
    @Published var mode: SourceMode = .photos
    @Published private(set) var folder: URL?
    @Published var allowCloud = false
    @Published private(set) var snapshot = SearchSnapshot()
    @Published private(set) var isBusy = false
    @Published private(set) var stopping = false
    @Published private(set) var manuallyPaused = false
    @Published private(set) var isAuxiliaryBusy = false
    @Published private(set) var hasSearched = false
    @Published var selected: Candidate?
    @Published var alertMessage: String?
    private var token: CancelFlag?
    private var handledLaunch = false

    func handleLaunchArguments() {
        guard !handledLaunch else { return }
        handledLaunch = true
        LocalDiagnostics.shared.log("application_open", flush: true)
        let args = CommandLine.arguments
        // Explicit folder mode only; useful for testing and optional command-line launch.
        guard args.count == 4, args[1] == "--open-folder" else { return }
        let referenceURL = URL(fileURLWithPath: args[2])
        let folderURL = URL(fileURLWithPath: args[3], isDirectory: true)
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &directory), directory.boolValue else { return }
        loadReference(url: referenceURL)
        folder = folderURL
        mode = .folder
        // Defer until Picker's source-change handler runs.
        DispatchQueue.main.async { self.search() }
    }

    var canEditInputs: Bool { !isBusy && !isAuxiliaryBusy }
    var canSearch: Bool { canEditInputs && reference != nil && (mode == .photos || folder != nil) }
    var queryImage: CGImage? {
        guard let reference else { return nil }
        if let crop { return ImageFiles.crop(reference, normalized: crop) }
        return reference
    }
    func chooseReference() {
        guard canEditInputs else { return }
        let panel = NSOpenPanel()
        panel.title = "选择参考图片"
        panel.prompt = "导入"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]
        if panel.runModal() == .OK, let url = panel.url { loadReference(url: url) }
    }
    func loadReference(url: URL) {
        guard canEditInputs else { return }
        guard let payload = ImageFiles.load(url, maxSide: 2048) else {
            alertMessage = "无法打开这张图片，请选择 JPG、PNG、HEIC 等可读取的图像。"; return
        }
        assignReference(payload.image, name: url.lastPathComponent)
    }
    func loadReference(data: Data, label: String) {
        guard canEditInputs else { return }
        guard let image = ImageFiles.load(data: data, maxSide: 2048) else {
            alertMessage = "无法读取图片数据，请试试另存为 PNG 或 JPG 再导入。"; return
        }
        assignReference(image, name: label)
    }
    func pasteReference() {
        guard canEditInputs else { return }
        let board = NSPasteboard.general
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let url = urls.first, url.isFileURL, ImageFiles.supportedExtensions.contains(url.pathExtension.lowercased()) {
            loadReference(url: url); return
        }
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            if let data = board.data(forType: type), let image = ImageFiles.load(data: data, maxSide: 2048) {
                assignReference(image, name: "剪贴板图片"); return
            }
        }
        if let image = NSImage(pasteboard: board), let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
            let raster = Raster(image: cg, maxSide: 2048), let rendered = raster.image() {
            assignReference(rendered, name: "剪贴板图片"); return
        }
        alertMessage = "剪贴板中没有可读取的图片。请先复制头像、截图或图片文件。"
    }
    func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
        guard canEditInputs, let first = providers.first else { return false }
        if first.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            first.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { value, _ in
                let url: URL?
                if let value = value as? URL { url = value }
                else if let value = value as? Data { url = URL(dataRepresentation: value, relativeTo: nil) }
                else { url = nil }
                DispatchQueue.main.async {
                    if let url { self.loadReference(url: url) }
                    else { self.alertMessage = "无法读取拖入的文件。" }
                }
            }
            return true
        }
        if let type = [UTType.png.identifier, UTType.jpeg.identifier, UTType.tiff.identifier, UTType.image.identifier]
            .first(where: { first.hasItemConformingToTypeIdentifier($0) }) {
            first.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                DispatchQueue.main.async {
                    if let data { self.loadReference(data: data, label: "拖入的图片") }
                    else { self.alertMessage = "无法读取拖入的图片。" }
                }
            }
            return true
        }
        return false
    }
    private func assignReference(_ image: CGImage, name: String) {
        reference = image; referenceName = name; crop = nil
        invalidate()
    }
    func clearReference() {
        guard canEditInputs else { return }
        reference = nil; referenceName = ""; crop = nil
        invalidate()
    }
    func setCrop(_ rect: CGRect?) {
        guard canEditInputs else { return }
        if let rect, let reference, ImageFiles.crop(reference, normalized: rect) == nil {
            alertMessage = "框选区域太小，请重新框选。"; return
        }
        crop = rect
        invalidate()
    }
    func chooseFolder() {
        guard canEditInputs else { return }
        let panel = NSOpenPanel()
        panel.title = "选择需要搜索的照片文件夹"
        panel.prompt = "选择文件夹"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            folder = url
            mode = .folder
            invalidate()
        }
    }
    func invalidate() {
        guard canEditInputs else { return }
        snapshot = SearchSnapshot()
        hasSearched = false
        stopping = false
        manuallyPaused = false
        selected = nil
    }
    func search() {
        guard canSearch, let query = queryImage else { return }
        let flag = CancelFlag()
        token = flag
        isBusy = true
        hasSearched = true
        stopping = false
        manuallyPaused = false
        LocalDiagnostics.shared.log("search_requested source=\(mode == .photos ? "photos" : "folder") cloudDownload=\(allowCloud)", flush: true)
        snapshot = SearchSnapshot(phase: .preparing, message: mode == .photos ? "等待照片图库授权或读取图库…" : "枚举文件夹中的图片…")
        if mode == .folder, let folder {
            launch(query: query, source: .folder(folder), flag: flag)
            return
        }
        func authorized(_ status: PHAuthorizationStatus) {
            guard token === flag else { return }
            LocalDiagnostics.shared.log("photos_authorization status=\(status.rawValue)", flush: true)
            if flag.isCancelled { finishEarly(.stopped, "已停止搜索。"); return }
            switch status {
            case .authorized, .limited:
                launch(query: query, source: .photos, flag: flag)
            case .denied, .restricted:
                finishEarly(.failed, "未获得照片图库访问权限。请到「系统设置 → 隐私与安全性 → 照片」允许本应用访问，或选择本地文件夹。")
            case .notDetermined:
                finishEarly(.failed, "照片图库授权尚未完成，请再次尝试。")
            @unknown default:
                finishEarly(.failed, "无法确认照片图库权限，请使用本地文件夹模式。")
            }
        }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { response in
                DispatchQueue.main.async { authorized(response) }
            }
        } else { authorized(status) }
    }
    private func finishEarly(_ phase: SearchPhase, _ message: String) {
        snapshot = SearchSnapshot(phase: phase, revision: snapshot.revision + 1, message: message)
        isBusy = false; stopping = false; manuallyPaused = false; token = nil
        LocalDiagnostics.shared.log("search_end_early phase=\(phase.rawValue)", flush: true)
    }
    private func launch(query: CGImage, source: SearchSource, flag: CancelFlag) {
        let cloud = allowCloud
        DispatchQueue.global(qos: SearchEngine.usesParallelScan ? .userInitiated : .utility).async {
            SearchEngine.run(reference: query, source: source, allowCloud: cloud, token: flag) { update in
                DispatchQueue.main.async {
                    guard self.token === flag, update.revision >= self.snapshot.revision else { return }
                    self.snapshot = update
                    if update.phase == .completed || update.phase == .stopped || update.phase == .failed {
                        self.isBusy = false; self.stopping = false; self.manuallyPaused = false; self.token = nil
                    }
                }
            }
        }
    }
    func stop() {
        guard let token else { return }
        if stopping { return }
        token.cancel()
        LocalDiagnostics.shared.log("user_stop_requested", flush: true)
        manuallyPaused = false
        stopping = true
    }
    func togglePause() {
        guard let token, !stopping else { return }
        manuallyPaused.toggle()
        token.setPaused(manuallyPaused)
        LocalDiagnostics.shared.log(manuallyPaused ? "user_pause_requested" : "user_resume_requested", flush: true)
    }
    func beginAuxiliary(_ kind: String) -> Bool {
        guard !isBusy, !isAuxiliaryBusy else { return false }
        isAuxiliaryBusy = true
        LocalDiagnostics.shared.log("auxiliary_start kind=\(kind)", flush: true)
        return true
    }
    func endAuxiliary(_ kind: String, success: Bool) {
        guard isAuxiliaryBusy else { return }
        isAuxiliaryBusy = false
        LocalDiagnostics.shared.log("auxiliary_end kind=\(kind) success=\(success)", flush: true)
    }
    func cancelForExit(_ reason: String) {
        if token != nil || isAuxiliaryBusy {
            LocalDiagnostics.shared.log("exit_cleanup reason=\(reason) scanActive=\(token != nil) auxiliaryActive=\(isAuxiliaryBusy)", flush: true)
        }
        token?.cancel()
    }
    func openLogs() {
        guard LocalDiagnostics.shared.fileURL != nil else {
            alertMessage = "无法创建运行日志。请检查 ~/Library/Logs/PhotoMatch 的写入权限。"
            return
        }
        NSWorkspace.shared.open(LocalDiagnostics.directory)
    }
    func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") {
            NSWorkspace.shared.open(url)
        }
    }
}

enum OriginalExporter {
    // Export is initiated only by an explicit Save panel action; no photo library writes.
    @MainActor static func chooseDestination(for candidate: Candidate, allowCloud: Bool, completion: @escaping (Result<URL, Error>) -> Void) -> Bool {
        let resource: PHAssetResource?
        let name: String
        switch candidate.item {
        case .file(let url): resource = nil; name = url.lastPathComponent
        case .photo(let asset):
            guard let original = PhotosAccess.originalResource(asset) else {
                completion(.failure(ExportError.noResource)); return false
            }
            resource = original; name = original.originalFilename
        }
        let panel = NSSavePanel()
        panel.title = "导出未修改的原始照片"
        panel.prompt = "导出"
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = name
        if let type = UTType(filenameExtension: (name as NSString).pathExtension) { panel.allowedContentTypes = [type] }
        panel.allowsOtherFileTypes = true
        guard panel.runModal() == .OK, let destination = panel.url else { return false }
        if case .file(let source) = candidate.item, source.standardizedFileURL == destination.standardizedFileURL {
            completion(.failure(ExportError.sameFile)); return false
        }

        let temp = destination.deletingLastPathComponent().appendingPathComponent(".PhotoMatch-export-" + UUID().uuidString)
        let finish: @Sendable (Error?) -> Void = { error in
            OriginalExporter.finalize(temp: temp, destination: destination, error: error, completion: completion)
        }
        DispatchQueue.global(qos: .utility).async {
            switch candidate.item {
            case .file(let url):
                do { try FileManager.default.copyItem(at: url, to: temp); finish(nil) }
                catch { finish(error) }
            case .photo:
                guard let resource else { finish(ExportError.noResource); return }
                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = allowCloud
                PHAssetResourceManager.default().writeData(for: resource, toFile: temp, options: options) { error in
                    finish(error)
                }
            }
        }
        return true
    }
    private static func finalize(temp: URL, destination: URL, error: Error?, completion: @escaping (Result<URL, Error>) -> Void) {
        let result: Result<URL, Error>
        do {
            if let error { throw error }
            let fm = FileManager.default
            // The Save panel confirms any replacement. The library itself is never changed.
            if fm.fileExists(atPath: destination.path) {
                _ = try fm.replaceItemAt(destination, withItemAt: temp)
            } else {
                try fm.moveItem(at: temp, to: destination)
            }
            result = .success(destination)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            result = .failure(error)
        }
        DispatchQueue.main.async { completion(result) }
    }
    private enum ExportError: LocalizedError {
        case noResource, sameFile
        var errorDescription: String? {
            switch self {
            case .noResource: return "没有找到可导出的原始照片资源。"
            case .sameFile: return "请选择其他保存位置，不能覆盖原文件本身。"
            }
        }
    }
}
