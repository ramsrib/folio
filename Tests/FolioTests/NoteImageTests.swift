import AppKit
import ImageIO
import Testing
@testable import Folio

@MainActor
@Suite("Note images")
struct NoteImageTests {
    nonisolated private static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jKE0AAAAASUVORK5CYII=")!

    @Test("Remote images start enabled and the setting remembers an opt-out")
    func remoteImagePreference() {
        let key = "folio.load_remote_images"
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: key)
        defer {
            if let previous { defaults.set(previous, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
        defaults.removeObject(forKey: key)
        let settings = AppSettings()
        #expect(settings.loadRemoteImages)
        settings.loadRemoteImages = false
        #expect(!AppSettings().loadRemoteImages)
    }

    @Test("Encoded local paths and Obsidian widths resolve independently")
    func imagePaths() throws {
        let note = URL(fileURLWithPath: "/vault/docs/note.md")
        let root = URL(fileURLWithPath: "/vault")
        let image = NoteImageReference("my%20image.png|300", wiki: true)
        #expect(image.width == 300)
        #expect(image.localURLs(noteURL: note, vaultURL: root).prefix(2).map(\.path)
                == ["/vault/docs/my image.png", "/vault/my image.png"])
        #expect(NoteImageReference("my%20image.png").path == "my image.png")
        #expect(NoteImageReference("img|300.png", wiki: true).path == "img|300.png")
        #expect(NoteImageReference("https://example.com/my%20image.png").remoteURL?.absoluteString
                == "https://example.com/my%20image.png")
    }

    @Test("Inline and linked badges render as images with their copy and link destinations")
    func inlineImages() throws {
        let renderer = NoteTextRenderer(bodySize: 17, family: .system, contentWidth: 660)
        let text = "hi [![build](https://example.com/badge.svg)](https://example.com/) ![[pic.png|300]]"
        let rendered = renderer.render([Block(kind: .paragraph(text: text))])
        var images: [(ScaledImageAttachment, NSRange)] = []
        rendered.enumerateAttribute(.attachment, in: rendered.fullRange) { value, range, _ in
            if let image = value as? ScaledImageAttachment { images.append((image, range)) }
        }
        try #require(images.count == 2)
        #expect(rendered.string == "hi \u{FFFC} \u{FFFC}")
        #expect(images[0].0.label == "build")
        #expect(images[0].0.reference.remoteURL?.lastPathComponent == "badge.svg")
        #expect(rendered.attribute(.link, at: images[0].1.location, effectiveRange: nil) as? URL
                == URL(string: "https://example.com/"))
        #expect(rendered.attribute(.folioSource, at: images[0].1.location, effectiveRange: nil) as? String
                == "![build](https://example.com/badge.svg)")
        #expect(images[1].0.reference.width == 300)
        let code = renderer.render([Block(kind: .paragraph(text: "example: \u{60}![alt](image.png)\u{60}"))])
        #expect(code.string == "example: ![alt](image.png)")
    }

    @Test("A decoded image takes its requested width and fits a narrower column")
    func imageBounds() throws {
        let source = try #require(CGImageSourceCreateWithData(Self.png as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let attachment = ScaledImageAttachment(reference: NoteImageReference("image.png|300", wiki: true),
                                               label: "image", font: .systemFont(ofSize: 17), color: .labelColor)
        attachment.display(image)
        for (column, expected) in [(660.0, 300.0), (200.0, 200.0)] {
            let container = NSTextContainer(size: NSSize(width: column, height: 1000))
            let bounds = attachment.attachmentBounds(for: container,
                proposedLineFragment: .init(x: 0, y: 0, width: column, height: 20),
                glyphPosition: .zero, characterIndex: 0)
            #expect(bounds.size == NSSize(width: expected, height: expected))
        }
    }

    @Test("Local files are decoded asynchronously using their decoded path")
    func localLoad() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.png.write(to: root.appendingPathComponent("my image.png"))
        let svg = #"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="10"><rect width="20" height="10" fill="red"/></svg>"#
        try svg.write(to: root.appendingPathComponent("badge.svg"), atomically: true, encoding: .utf8)
        let first = await NoteImageLoader.load(NoteImageReference("my%20image.png"), noteURL: nil,
                                               vaultURL: root, allowsRemote: false)
        #expect(first?.width == 1)
        let badge = await NoteImageLoader.load(NoteImageReference("badge.svg"), noteURL: nil,
                                               vaultURL: root, allowsRemote: false)
        #expect(badge?.width == 20)
        #expect(badge?.height == 10)
    }

    @Test("HTTPS images load and cached images still honor the setting")
    func remoteLoad() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ImageResponse.self]
        let reference = NoteImageReference("https://example.com/\(UUID()).png")
        let off = await NoteImageLoader.load(reference, noteURL: nil, vaultURL: nil,
                                             allowsRemote: false, configuration: configuration)
        #expect(off == nil)
        let image = await NoteImageLoader.load(reference, noteURL: nil, vaultURL: nil,
                                                allowsRemote: true, configuration: configuration)
        #expect(image?.height == 1)
        let cached = await NoteImageLoader.load(reference, noteURL: nil, vaultURL: nil,
                                                allowsRemote: true)
        #expect(cached === image)
        let disabled = await NoteImageLoader.load(reference, noteURL: nil, vaultURL: nil, allowsRemote: false)
        #expect(disabled == nil)
    }

    @Test("The image session follows HTTPS redirects and refuses a downgrade", arguments: ["https", "http"])
    func remoteRedirect(scheme: String) async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ImageResponse.self]
        let reference = NoteImageReference("https://example.com/\(UUID())/redirect-\(scheme)")
        let image = await NoteImageLoader.load(reference, noteURL: nil, vaultURL: nil,
                                               allowsRemote: true, configuration: configuration)
        #expect(image?.height == (scheme == "https" ? 1 : nil))
    }

    @Test("The remote image cap checks both the length header and the streamed body",
          arguments: ["large-header", "large-stream", "at-limit"])
    func downloadLimit(fixture: String) async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ImageResponse.self]
        let reference = NoteImageReference("https://example.com/\(UUID())/\(fixture)")
        let image = await NoteImageLoader.load(reference, noteURL: nil, vaultURL: nil,
                                               allowsRemote: true, configuration: configuration)
        #expect(image?.width == (fixture == "at-limit" ? 1 : nil))
    }

    // URLProtocol requires restating Sendable. The fixture adds no shared instance state.
    private final class ImageResponse: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let url = request.url!
            let fixture = url.lastPathComponent
            if fixture.hasPrefix("redirect-") {
                var destination = URLComponents(url: url.deletingLastPathComponent().appendingPathComponent("image"),
                                                resolvingAgainstBaseURL: false)!
                destination.scheme = String(fixture.dropFirst("redirect-".count))
                let redirected = destination.url!
                let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil,
                                               headerFields: ["Location": redirected.absoluteString])!
                client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: redirected), redirectResponse: response)
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            let data = NoteImageTests.png
            let limit = 16 * 1024 * 1024
            let headers: [String: String]?
            switch fixture {
            case "large-header": headers = ["Content-Length": String(limit + 1)]
            case "large-stream", "at-limit": headers = nil
            default: headers = ["Content-Length": String(data.count)]
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            if fixture == "large-stream" || fixture == "at-limit" {
                let size = fixture == "at-limit" ? limit : limit + 1
                let padding = Data(count: 256 * 1024)
                for start in stride(from: data.count, to: size, by: padding.count) {
                    client?.urlProtocol(self, didLoad: padding.prefix(size - start))
                }
            }
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }
}
