import AppKit
import ImageIO
import UniformTypeIdentifiers

struct Attachment: Identifiable, Equatable {
    var url: URL
    /// 이미지는 앱 폴더에 사본을 두고 내용을 직접 전달한다. 그 밖의 파일은 원래 경로만 알려 준다.
    var isImage: Bool
    var name: String
    var id: URL { url }
}

enum Attachments {
    static let maxPixels = 2000
    static let maxBytes = 3_500_000

    static func isImage(_ path: String) -> Bool {
        UTType(filenameExtension: (path as NSString).pathExtension)?.conforms(to: .image) == true && !path.lowercased().hasSuffix(".svg")
    }

    static func make(from url: URL, storage: URL) -> Attachment? {
        guard isImage(url.path) else {
            return FileManager.default.fileExists(atPath: url.path) ? Attachment(url: url, isImage: false, name: url.lastPathComponent) : nil
        }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return make(from: data, name: url.lastPathComponent, storage: storage) ?? Attachment(url: url, isImage: false, name: url.lastPathComponent)
    }

    /// 에이전트가 받는 형식과 크기에 맞춘다.
    static func make(from data: Data, name: String, storage: URL) -> Attachment? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let type = (CGImageSourceGetType(source) as String?).flatMap { UTType($0) }
        var output = data
        var fileExtension = type?.preferredFilenameExtension ?? "png"
        if ![UTType.png, .jpeg, .gif, .webP].contains(type) || max(width, height) > maxPixels || data.count > maxBytes {
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceThumbnailMaxPixelSize: min(maxPixels, max(width, height))]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            let bitmap = NSBitmapImageRep(cgImage: image)
            guard let png = bitmap.representation(using: .png, properties: [:]) else { return nil }
            (output, fileExtension) = (png, "png")
            if png.count > maxBytes, let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) {
                (output, fileExtension) = (jpeg, "jpeg")
            }
        }
        let file = storage.appendingPathComponent("\(UUID().uuidString).\(fileExtension)")
        do {
            try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try output.write(to: file)
        } catch { return nil }
        return Attachment(url: file, isImage: true, name: name)
    }

    static func mediaType(_ url: URL) -> String { UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "image/png" }

    /// 붙여넣기에 파일이나 이미지가 있으면 꺼낸다. 글자가 함께 있으면 글자를 우선한다.
    static func read(_ pasteboard: NSPasteboard, storage: URL) -> [Attachment] {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            return urls.compactMap { make(from: $0, storage: storage) }
        }
        guard pasteboard.string(forType: .string) == nil, let data = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff) else { return [] }
        return make(from: data, name: "붙여넣은 이미지", storage: storage).map { [$0] } ?? []
    }
}
