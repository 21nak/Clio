import AppKit
import ClipCore
import Foundation
import QuickLookUI

private final class QuickLookPreviewItem: NSObject, QLPreviewItem {
    let previewItemURL: URL?
    let previewItemTitle: String?

    init(url: URL, title: String) {
        self.previewItemURL = url
        self.previewItemTitle = title
        super.init()
    }
}

@MainActor
public final class QuickLookController: NSObject, @preconcurrency QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private let storage: any ClipStorageProtocol
    private var currentPreviewItem: QuickLookPreviewItem?
    private var tempFileURL: URL?

    public init(storage: any ClipStorageProtocol) {
        self.storage = storage
        super.init()
    }

    public var isVisible: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
    }

    public func togglePreview(for item: ClipItem) {
        if isVisible {
            closeIfVisible()
            return
        }
        showPreview(for: item)
    }

    public func showPreview(for item: ClipItem) {
        cleanupTempFile()
        guard let url = preparePreviewURL(for: item) else { return }

        currentPreviewItem = QuickLookPreviewItem(url: url, title: item.title)

        let panel = QLPreviewPanel.shared()!
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    public func closeIfVisible() {
        if QLPreviewPanel.sharedPreviewPanelExists() {
            let panel = QLPreviewPanel.shared()!
            if panel.isVisible {
                panel.orderOut(nil)
            }
        }
        cleanupTempFile()
    }

    private func preparePreviewURL(for item: ClipItem) -> URL? {
        // 1. Local file URL directly
        if item.contentType == .file,
           let firstPath = item.previewMeta.filePaths?.first,
           FileManager.default.fileExists(atPath: firstPath) {
            return URL(fileURLWithPath: firstPath)
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClioQuickLook", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        // 2. Image: materialize full resolution representation
        if item.contentType == .image {
            if let reps = try? storage.fetchRepresentations(forItemID: item.id) {
                for targetUTI in ImageTypeSupport.preferredImageUTIs {
                    if let rep = reps.first(where: { $0.uti == targetUTI }),
                       let data = try? storage.loadRepresentationData(rep) {
                        let ext = ImageTypeSupport.fileExtension(forUTI: targetUTI)
                        let fileURL = tempDir.appendingPathComponent("\(item.id).\(ext)")
                        if (try? data.write(to: fileURL, options: .atomic)) != nil {
                            tempFileURL = fileURL
                            return fileURL
                        }
                    }
                }
                if let rep = reps.first(where: { ImageTypeSupport.isImageUTI($0.uti) }),
                   let data = try? storage.loadRepresentationData(rep) {
                    let ext = ImageTypeSupport.fileExtension(forUTI: rep.uti)
                    let fileURL = tempDir.appendingPathComponent("\(item.id).\(ext)")
                    if (try? data.write(to: fileURL, options: .atomic)) != nil {
                        tempFileURL = fileURL
                        return fileURL
                    }
                }
            }
            if let firstPath = item.previewMeta.filePaths?.first,
               FileManager.default.fileExists(atPath: firstPath) {
                return URL(fileURLWithPath: firstPath)
            }
            if let thumb = item.thumbnailPath {
                return storage.thumbnailURL(for: thumb)
            }
            return nil
        }

        // 3. RTF / HTML
        if item.contentType == .rtf || item.contentType == .html,
           let reps = try? storage.fetchRepresentations(forItemID: item.id) {
            let targetUTI = item.contentType == .rtf ? "public.rtf" : "public.html"
            let ext = item.contentType == .rtf ? "rtf" : "html"
            if let rep = reps.first(where: { $0.uti == targetUTI }),
               let data = try? storage.loadRepresentationData(rep) {
                let fileURL = tempDir.appendingPathComponent("\(item.id).\(ext)")
                if (try? data.write(to: fileURL, options: .atomic)) != nil {
                    tempFileURL = fileURL
                    return fileURL
                }
            }
        }

        // 4. Plain text / code / link / color
        let content = (try? storage.fetchClip(id: item.id))?.plainText ?? item.plainText ?? item.title
        let fileURL = tempDir.appendingPathComponent("\(item.id).txt")
        if (try? Data(content.utf8).write(to: fileURL, options: .atomic)) != nil {
            tempFileURL = fileURL
            return fileURL
        }
        return nil
    }

    private func cleanupTempFile() {
        if let tempFileURL {
            try? FileManager.default.removeItem(at: tempFileURL)
            self.tempFileURL = nil
        }
        currentPreviewItem = nil
    }

    // MARK: - QLPreviewPanelDataSource

    public func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        currentPreviewItem == nil ? 0 : 1
    }

    public func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        currentPreviewItem
    }
}
