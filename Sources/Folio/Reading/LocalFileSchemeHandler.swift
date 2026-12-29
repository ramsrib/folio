import Foundation
import UniformTypeIdentifiers
import WebKit

/// Serves Folio's bundled web assets (`folio-asset://web/<file>`) from
/// `Bundle.module` so the reader never touches the network or embeds huge
/// inline scripts.
final class FolioAssetSchemeHandler: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url,
              url.scheme == "folio-asset",
              url.host == "web" else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        let name = url.lastPathComponent
        guard !name.isEmpty, !name.contains(".."),
              let fileURL = Self.webResourceURL(named: name),
              let data = try? Data(contentsOf: fileURL) else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let mime = Self.mimeType(for: fileURL)
        let response = URLResponse(url: url, mimeType: mime,
                                   expectedContentLength: data.count, textEncodingName: "utf-8")
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}

    nonisolated static func webResourceURL(named name: String) -> URL? {
        // SwiftPM Bundle.module with `.copy("Resources/Web")` puts files under `Web/<name>`
        if let url = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Web") {
            return url
        }
        if let url = Bundle.module.url(forResource: name, withExtension: nil) {
            return url
        }
        return nil
    }

    nonisolated static func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "css":  return "text/css"
        case "js":   return "application/javascript"
        case "svg":  return "image/svg+xml"
        case "png":  return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif":  return "image/gif"
        case "webp": return "image/webp"
        case "html", "htm": return "text/html"
        default:
            return UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        }
    }
}

/// Jailed local-file handler (`folio-file://local/<abs-path>`) for images and
/// local assets referenced inside Markdown documents. Refuses any path outside
/// the currently open repository root or the active file's parent directory.
@MainActor
final class FolioLocalFileSchemeHandler: NSObject, WKURLSchemeHandler {
    var allowedRoots: [URL] = []

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url,
              url.scheme == "folio-file" else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        let target = URL(fileURLWithPath: url.path).resolvingSymlinksInPath()
        guard isAllowed(target),
              let data = try? Data(contentsOf: target) else {
            urlSchemeTask.didFailWithError(URLError(.noPermissionsToReadFile))
            return
        }
        let mime = FolioAssetSchemeHandler.mimeType(for: target)
        let response: URLResponse = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": mime,
                "Content-Length": "\(data.count)",
                "Cache-Control": "no-store, no-cache, must-revalidate",
            ]
        ) ?? URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil)
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}

    private func isAllowed(_ resolvedTarget: URL) -> Bool {
        let path = resolvedTarget.path
        for root in allowedRoots {
            let rootPath = root.resolvingSymlinksInPath().path
            if path == rootPath || path.hasPrefix(rootPath + "/") { return true }
        }
        return false
    }
}
