import Foundation

extension FindModel {
    static func ranges(of query: String, in string: String, options: String.CompareOptions) -> [NSRange] {
        guard !query.isEmpty else { return [] }
        let text = string as NSString
        var result: [NSRange] = []
        var next = 0
        while next < text.length {
            let match = text.range(of: query, options: options,
                                   range: NSRange(location: next, length: text.length - next))
            guard match.location != NSNotFound else { break }
            result.append(match)
            next = match.location + max(match.length, 1)
        }
        return result
    }
}
