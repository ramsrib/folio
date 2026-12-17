import Foundation

enum DiffBaseline: String, CaseIterable, Identifiable, Sendable {
    case head
    case lastCommit
    case lastViewed

    var id: String { rawValue }

    var label: String {
        switch self {
        case .head:       return "Uncommitted"
        case .lastCommit: return "Previous Commit"
        case .lastViewed: return "Since Opened"
        }
    }
}

/// Computes a line-level diff between a baseline version and the current document,
/// producing a `MarkdownHTMLRenderer.DiffOverlay` that highlights additions and
/// deleted blocks directly inside the rendered Markdown view.
enum DocumentDiff {
    struct Computed: Sendable {
        let overlay: MarkdownHTMLRenderer.DiffOverlay
        let addedLines: Int
        let removedLines: Int

        var isEmpty: Bool { addedLines == 0 && removedLines == 0 }
    }

    nonisolated static func compute(baseline: String, current: String) -> Computed {
        if baseline == current {
            return Computed(
                overlay: .init(addedLines: [], deletedBeforeLine: [:]),
                addedLines: 0,
                removedLines: 0
            )
        }

        let oldLines = splitLines(baseline)
        let newLines = splitLines(current)
        let diff = newLines.difference(from: oldLines)

        var insertedSet: Set<Int> = []   // 1-based line numbers in `current`
        var removedOldIndices: Set<Int> = []
        for change in diff {
            switch change {
            case .insert(let offset, _, _):
                insertedSet.insert(offset + 1)
            case .remove(let offset, _, _):
                removedOldIndices.insert(offset)
            }
        }

        // Walk old and new lines together to anchor contiguous deleted chunks
        // right before the next surviving line in `current`.
        var deletedBeforeLine: [Int: [String]] = [:]
        var oldIdx = 0
        var newIdx = 0
        while oldIdx < oldLines.count || newIdx < newLines.count {
            if oldIdx < oldLines.count && removedOldIndices.contains(oldIdx) {
                var chunk: [String] = []
                while oldIdx < oldLines.count && removedOldIndices.contains(oldIdx) {
                    chunk.append(oldLines[oldIdx])
                    oldIdx += 1
                }
                let anchorLine = newIdx < newLines.count ? (newIdx + 1) : Int.max
                let text = chunk.joined(separator: "\n")
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    deletedBeforeLine[anchorLine, default: []].append(text)
                }
            } else if newIdx < newLines.count && insertedSet.contains(newIdx + 1) {
                newIdx += 1
            } else {
                oldIdx += 1
                newIdx += 1
            }
        }

        return Computed(
            overlay: .init(addedLines: insertedSet, deletedBeforeLine: deletedBeforeLine),
            addedLines: insertedSet.count,
            removedLines: removedOldIndices.count
        )
    }

    nonisolated private static func splitLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        return text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map(String.init)
    }
}
