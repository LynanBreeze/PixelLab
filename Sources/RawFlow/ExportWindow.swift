import SwiftUI
import AppKit
import Photos

/// Separate window: choose format/size/color space, then save to a folder,
/// add to Photos, or hand the files to AirDrop / the system share sheet.
struct ExportWindow: View {
    @Environment(AppModel.self) var model
    @AppStorage("export.format") private var format: ExportFormat = .jpeg
    @AppStorage("export.quality") private var quality = 0.92
    @AppStorage("export.size") private var size: ExportSize = .original
    @AppStorage("export.colorSpace") private var colorSpace: ExportColorSpace = .sRGB
    @AppStorage("export.metadata") private var keepMetadata = true
    @AppStorage("export.folder") private var folderPath = ""
    @State private var result = ""
    @State private var shareAnchor = AnchorHolder()

    var targets: [ImageItem] { model.selection.isEmpty ? model.images : model.selectedItems }
    var options: ExportOptions {
        ExportOptions(format: format, quality: quality, size: size, colorSpace: colorSpace, keepMetadata: keepMetadata)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            settings
            Divider()
            destinations
            if model.exporting || !result.isEmpty || !model.exportStatus.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    if model.exporting { ProgressView(value: model.exportProgress) }
                    Text(model.exporting ? model.exportStatus : (model.exportStatus.isEmpty ? result : model.exportStatus))
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 22).padding(.top, 34).padding(.bottom, 22)
        .frame(width: 440)
        .background(.ultraThinMaterial)
        .disabled(model.exporting)
    }

    var header: some View {
        HStack(spacing: 12) {
            ZStack {
                ForEach(Array(targets.prefix(3).enumerated().reversed()), id: \.element.id) { i, item in
                    Group {
                        if let t = item.thumbnail { Image(nsImage: t).resizable().scaledToFill() }
                        else { Rectangle().fill(.white.opacity(0.1)) }
                    }
                    .frame(width: 64, height: 46).clipShape(RoundedRectangle(cornerRadius: 6))
                    .rotationEffect(.degrees(Double(i) * 5))
                    .offset(x: CGFloat(i) * 4, y: CGFloat(-i) * 2)
                }
            }
            .frame(width: 80, height: 56)
            VStack(alignment: .leading, spacing: 2) {
                Text(L("导出 %d 张照片", targets.count)).font(.headline)
                Text(model.selection.isEmpty ? L("未选择照片，将导出整个图库") : L("导出当前选中的照片"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    var settings: some View {
        Form {
            Picker(L("格式"), selection: $format) {
                ForEach(ExportFormat.allCases) { Text($0.rawValue).tag($0) }
            }
            if format.lossy {
                LabeledContent(L("质量")) {
                    HStack {
                        Slider(value: $quality, in: 0.5...1)
                        Text("\(Int(quality * 100))").monospacedDigit().frame(width: 30, alignment: .trailing)
                    }
                }
            }
            Picker(L("尺寸"), selection: $size) {
                ForEach(ExportSize.allCases) { Text($0.label).tag($0) }
            }
            Picker(L("色彩空间"), selection: $colorSpace) {
                ForEach(ExportColorSpace.allCases) { Text($0.rawValue).tag($0) }
            }
            Toggle(L("保留拍摄信息 (EXIF / GPS)"), isOn: $keepMetadata)
        }
        .formStyle(.columns)
    }

    var destinations: some View {
        VStack(spacing: 10) {
            Button { Task { await saveToFolder() } } label: {
                row("folder", L("存储到文件夹"),
                    folderPath.isEmpty ? L("选择位置…") : (folderPath as NSString).lastPathComponent)
            }
            Button { Task { await addToPhotos() } } label: {
                row("photo.on.rectangle", L("添加到照片"), L("存入「照片」图库"))
            }
            Button { Task { await share() } } label: {
                row("dot.radiowaves.left.and.right", L("AirDrop 与其他共享方式"), L("隔空投送、信息、邮件…"))
            }
            .background(ShareAnchor(holder: shareAnchor))
        }
        .buttonStyle(.glass)
        .disabled(targets.isEmpty)
    }

    func row(_ icon: String, _ title: String, _ detail: String) -> some View {
        HStack {
            Image(systemName: icon).frame(width: 22)
            Text(title)
            Spacer()
            Text(detail).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 4)
    }

    // MARK: actions

    func tempFolder() -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("PixelLabExport-\(UUID().uuidString.prefix(6))")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    func renderTemp() async -> [URL] {
        await model.renderExports(targets, options: options, to: tempFolder())
    }

    /// Renders, then shows the system share picker under the share row.
    func share() async {
        let files = await renderTemp()
        guard !files.isEmpty, let v = shareAnchor.view else { return }
        NSSharingServicePicker(items: files).show(relativeTo: v.bounds, of: v, preferredEdge: .minY)
    }

    func saveToFolder() async {
        let p = NSOpenPanel()
        p.canChooseFiles = false; p.canChooseDirectories = true; p.canCreateDirectories = true
        p.prompt = L("导出到这里")
        if !folderPath.isEmpty { p.directoryURL = URL(fileURLWithPath: folderPath) }
        guard p.runModal() == .OK, let folder = p.url else { return }
        folderPath = folder.path
        let files = await model.renderExports(targets, options: options, to: folder)
        result = L("已存储 %d 张到「%@」", files.count, folder.lastPathComponent)
        if !files.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(files) }
    }

    func addToPhotos() async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            result = L("没有「照片」的写入权限，请在 系统设置 › 隐私与安全性 › 照片 中允许 PixelLab")
            return
        }
        let files = await renderTemp()
        do {
            try await PHPhotoLibrary.shared().performChanges {
                for f in files {
                    PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: f, options: nil)
                }
            }
            result = L("已添加 %d 张到「照片」", files.count)
        } catch {
            result = L("添加到照片失败：%@", error.localizedDescription)
        }
        for f in files { try? FileManager.default.removeItem(at: f) }
    }
}

/// Gives AppKit an NSView the size of the share row to anchor the picker to.
final class AnchorHolder { weak var view: NSView? }

struct ShareAnchor: NSViewRepresentable {
    let holder: AnchorHolder
    func makeNSView(context: Context) -> NSView { let v = NSView(); holder.view = v; return v }
    func updateNSView(_ v: NSView, context: Context) { holder.view = v }
}
