import Foundation
import ImageIO
import Synchronization
#if os(macOS)
import AppKit
#endif

struct NoteImageReference: Hashable, Sendable {
    let path: String
    let width: CGFloat?
    let remoteURL: URL?
    private let isLocal: Bool

    init(_ source: String, wiki: Bool = false) {
        var path = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.hasPrefix("<"), path.hasSuffix(">") { path = String(path.dropFirst().dropLast()) }
        if wiki, let pipe = path.lastIndex(of: "|"),
           let pixels = Double(path[path.index(after: pipe)...].trimmingCharacters(in: .whitespaces)),
           pixels.isFinite, pixels > 0 {
            width = CGFloat(pixels)
            path = String(path[..<pipe]).trimmingCharacters(in: .whitespaces)
        } else {
            width = nil
        }
        let url = URL(string: path)
        isLocal = url?.scheme == nil || url?.isFileURL == true
        remoteURL = url?.scheme?.lowercased() == "https" && url?.host != nil ? url : nil
        if let url, url.isFileURL {
            self.path = url.path
        } else if url?.scheme != nil {
            self.path = path
        } else {
            self.path = path.removingPercentEncoding ?? path
        }
    }

    func localURLs(noteURL: URL?, vaultURL: URL?) -> [URL] {
        guard !path.isEmpty, isLocal else { return [] }
        if path.hasPrefix("/") { return [URL(fileURLWithPath: path)] }
        return [noteURL?.deletingLastPathComponent().appendingPathComponent(path),
                vaultURL?.appendingPathComponent(path), URL(fileURLWithPath: path)].compactMap { $0 }
    }
}

/// The AppKit/SwiftUI callers stay on the main actor. File access and decoding
/// happen on the generic executor, and ImageIO downsamples before allocating pixels.
enum NoteImageLoader {
    private static let maxDimension = 3200
    private static let maxDownload = 16 * 1024 * 1024
    private static let cache = Mutex({
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 64
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }())

    private static let session = makeSession(configuration: .ephemeral)

    private static func makeSession(configuration: URLSessionConfiguration) -> URLSession {
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration, delegate: HTTPSRedirects(), delegateQueue: nil)
    }

    private final class HTTPSRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(request.url?.scheme?.lowercased() == "https" ? request : nil)
        }
    }

    @concurrent static func load(_ reference: NoteImageReference, noteURL: URL?, vaultURL: URL?,
                                allowsRemote: Bool, configuration: URLSessionConfiguration? = nil) async -> CGImage? {
        if let url = reference.remoteURL {
            guard allowsRemote else { return nil }
            let key = url.absoluteString
            if let hit = cachedImage(for: key) { return hit }
            let configuredSession = configuration.map(makeSession(configuration:))
            defer { configuredSession?.invalidateAndCancel() }
            let session = configuredSession ?? Self.session
            guard let (bytes, response) = try? await session.bytes(from: url),
                  let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  response.expectedContentLength <= maxDownload else { return nil }
            var data = Data()
            if response.expectedContentLength > 0 { data.reserveCapacity(Int(response.expectedContentLength)) }
            do {
                for try await byte in bytes {
                    guard data.count < maxDownload, !Task.isCancelled else { return nil }
                    data.append(byte)
                }
            } catch { return nil }
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = decode(source, svg: { data }) else { return nil }
            remember(image, for: key)
            return image
        }

        for candidate in reference.localURLs(noteURL: noteURL, vaultURL: vaultURL) {
            guard !Task.isCancelled else { return nil }
            let url = candidate.resolvingSymlinksInPath()
            guard let metadata = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
                  metadata.isRegularFile == true else { continue }
            let key = "\(url.path)|\(String(describing: metadata.contentModificationDate))|\(metadata.fileSize ?? 0)"
            if let hit = cachedImage(for: key) { return hit }
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = decode(source, svg: {
                      guard let size = metadata.fileSize, size <= maxDownload else { return nil }
                      return try? Data(contentsOf: url)
                  }) else { continue }
            remember(image, for: key)
            return image
        }
        return nil
    }

    private static func cachedImage(for key: String) -> CGImage? {
        cache.withLock { $0.object(forKey: key as NSString) }
    }

    private static func remember(_ image: CGImage, for key: String) {
        let cost = image.bytesPerRow * image.height
        cache.withLock { $0.setObject(image, forKey: key as NSString, cost: cost) }
    }

    private static func decode(_ source: CGImageSource, svg: () -> Data?) -> CGImage? {
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
        ] as CFDictionary
        if let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) { return image }
        #if os(macOS)
        // ImageIO recognizes SVG badges but cannot thumbnail them. Rasterize with
        // AppKit here so their first draw in the text view is as cheap as a PNG.
        let type = CGImageSourceGetType(source) as String?
        guard type == nil || type == "public.svg-image",
              let data = svg(), let vector = NSImage(data: data),
              vector.size.width.isFinite, vector.size.height.isFinite,
              vector.size.width > 0, vector.size.height > 0 else { return nil }
        let scale = min(1, CGFloat(maxDimension) / max(vector.size.width, vector.size.height))
        let width = max(1, Int((vector.size.width * scale).rounded()))
        let height = max(1, Int((vector.size.height * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        vector.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
        #else
        return nil
        #endif
    }
}
