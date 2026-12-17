import Foundation
import AppKit

/// External editor escape hatch for the rare case the user wants to hand-edit
/// a file or jump to a code reference at a specific line.
enum ExternalEditor: String, CaseIterable, Identifiable {
    case system
    case cursor
    case vscode
    case zed

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return "System Default"
        case .cursor: return "Cursor"
        case .vscode: return "Visual Studio Code"
        case .zed:    return "Zed"
        }
    }

    /// Open `url` in the chosen editor, jumping to `line` (1-based) when the
    /// editor's CLI or URL scheme supports it.
    @MainActor
    func open(_ url: URL, line: Int? = nil) {
        switch self {
        case .system:
            NSWorkspace.shared.open(url)
        case .cursor:
            if !openURLScheme("cursor", file: url, line: line) {
                openApp(bundleID: "com.todesktop.230313mzl4w4u92", fallbackName: "Cursor", file: url)
            }
        case .vscode:
            if !openURLScheme("vscode", file: url, line: line) {
                openApp(bundleID: "com.microsoft.VSCode", fallbackName: "Visual Studio Code", file: url)
            }
        case .zed:
            if !openURLScheme("zed", file: url, line: line) {
                openApp(bundleID: "dev.zed.Zed", fallbackName: "Zed", file: url)
            }
        }
    }

    @MainActor
    @discardableResult
    private func openURLScheme(_ scheme: String, file: URL, line: Int?) -> Bool {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "file"
        let suffix = line.map { ":\($0)" } ?? ""
        components.path = file.path + suffix
        guard let url = components.url,
              NSWorkspace.shared.urlForApplication(toOpen: url) != nil else { return false }
        return NSWorkspace.shared.open(url)
    }

    @MainActor
    @discardableResult
    private func openApp(bundleID: String, fallbackName: String, file: URL) -> Bool {
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            NSWorkspace.shared.open([file], withApplicationAt: appURL,
                                    configuration: NSWorkspace.OpenConfiguration())
            return true
        }
        let appPath = URL(fileURLWithPath: "/Applications/\(fallbackName).app")
        if FileManager.default.fileExists(atPath: appPath.path) {
            NSWorkspace.shared.open([file], withApplicationAt: appPath,
                                    configuration: NSWorkspace.OpenConfiguration())
            return true
        }
        return NSWorkspace.shared.open(file)
    }
}
