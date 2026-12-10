import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Картинки в чате: скрин из буфера (⌘V), перетащенный файл или выбранный скрепкой.
/// Хранятся в папке задачи (tasks/<id>/attachments), большие ужимаются до 2000 px по длинной стороне.
enum Attachments {
    static let imageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp"]

    static func dir(_ taskId: Int) -> URL {
        let d = Paths.taskDir(taskId).appendingPathComponent("attachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Сохранить картинку как PNG (или JPEG для фото), ужав до 2000 px.
    static func save(_ image: NSImage, taskId: Int) -> URL? {
        guard let tiff = image.tiffRepresentation, var rep = NSBitmapImageRep(data: tiff) else { return nil }
        let maxSide = 2000.0
        let w = Double(rep.pixelsWide), h = Double(rep.pixelsHigh)
        if max(w, h) > maxSide {
            let k = maxSide / max(w, h)
            let size = NSSize(width: (w * k).rounded(), height: (h * k).rounded())
            let small = NSImage(size: size)
            small.lockFocus()
            NSGraphicsContext.current?.imageInterpolation = .high
            image.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .copy, fraction: 1)
            small.unlockFocus()
            if let t = small.tiffRepresentation, let r = NSBitmapImageRep(data: t) { rep = r }
        }
        let png = rep.representation(using: .png, properties: [:])
        // большие фото в PNG выходят тяжёлыми — тогда JPEG
        let (data, ext): (Data?, String) = (png?.count ?? 0) > 4_000_000
            ? (rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]), "jpg") : (png, "png")
        guard let data else { return nil }
        let url = dir(taskId).appendingPathComponent(UUID().uuidString.prefix(8) + "." + ext)
        return (try? data.write(to: url)) != nil ? url : nil
    }

    static func save(fileURL: URL, taskId: Int) -> URL? {
        guard imageExts.contains(fileURL.pathExtension.lowercased()), let img = NSImage(contentsOf: fileURL) else { return nil }
        return save(img, taskId: taskId)
    }

    /// Картинки из буфера обмена: сам скрин или скопированные в Finder файлы-картинки. Пусто — значит, там текст.
    static func fromPasteboard(_ pb: NSPasteboard = .general, taskId: Int) -> [URL] {
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] {
            let imgs = urls.compactMap { save(fileURL: $0, taskId: taskId) }
            if !imgs.isEmpty { return imgs }
        }
        if pb.availableType(from: [.png, .tiff]) != nil, let img = NSImage(pasteboard: pb) {
            return save(img, taskId: taskId).map { [$0] } ?? []
        }
        return []
    }

    static func pick(taskId: Int) -> [URL] {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image]
        panel.prompt = "Прикрепить"
        guard panel.runModal() == .OK else { return [] }
        return panel.urls.compactMap { save(fileURL: $0, taskId: taskId) }
    }
}

/// Миниатюра картинки: в ленте и в поле ввода; клик — открыть в Просмотре.
struct ImageThumb: View {
    let path: String
    var height: CGFloat = 120
    var onRemove: (() -> Void)? = nil

    var body: some View {
        let img = Self.thumb(path, height: height)
        ZStack(alignment: .topTrailing) {
            Group {
                if let img {
                    Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
                } else {
                    Image(systemName: "photo").frame(width: height, height: height).foregroundStyle(Palette.faint)
                }
            }
            .frame(maxHeight: height)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Palette.border))
            .onTapGesture { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
            .help("Открыть в Просмотре")
            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).frame(width: 16, height: 16)
                        .background(Color.black.opacity(0.7), in: Circle()).foregroundStyle(.white)
                }.buttonStyle(.plain).padding(3)
            }
        }
    }

    /// Уменьшенная копия под высоту показа, из кэша. Раньше body каждый раз читал файл целиком (скриншот — несколько МБ),
    /// а в поле ввода body идёт на каждое нажатие клавиши.
    private static let cache: NSCache<NSString, NSImage> = { let c = NSCache<NSString, NSImage>(); c.countLimit = 200; return c }()

    static func thumb(_ path: String, height: CGFloat) -> NSImage? {
        let key = "\(path)@\(Int(height))" as NSString
        if let img = cache.object(forKey: key) { return img }
        let url = URL(fileURLWithPath: path) as CFURL
        guard let src = CGImageSourceCreateWithURL(url, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let w = (props?[kCGImagePropertyPixelWidth] as? CGFloat) ?? 1, h = (props?[kCGImagePropertyPixelHeight] as? CGFloat) ?? 1
        let side = height * 2 * max(1, w / max(h, 1))   // высота показа ×2 (Retina); ширину — по пропорциям
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: min(side, max(w, h))]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        // размер в точках — как у самого файла (с учётом его DPI), иначе раскладка рядом стоящих миниатюр поменяется
        let pt = 72 / ((props?[kCGImagePropertyDPIWidth] as? CGFloat) ?? 72), k = CGFloat(cg.width) / max(w, 1)
        let img = NSImage(cgImage: cg, size: NSSize(width: w * pt * k, height: h * pt * k))
        cache.setObject(img, forKey: key)
        return img
    }
}
