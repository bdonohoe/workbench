import Foundation

// UTF-16 offsets into an AttributedString, which is how text layout and
// NSRange count. `AttributedString.utf16` gives them directly from macOS
// 26; before, they're counted through the text.

extension AttributedString {
    /// Where `index` is, in UTF-16 offsets from the start.
    func utf16Offset(of index: Index) -> Int {
        utf16Offsets(of: startIndex..<index).upperBound
    }

    /// Where `range` is, in UTF-16 offsets from the start.
    func utf16Offsets(of range: Range<Index>) -> Range<Int> {
        if #available(macOS 26, iOS 26, *) {
            let start = utf16.distance(from: startIndex, to: range.lowerBound)
            return start..<(start + utf16.distance(from: range.lowerBound, to: range.upperBound))
        }
        let start = String(self[startIndex..<range.lowerBound].characters).utf16.count
        return start..<(start + String(self[range].characters).utf16.count)
    }

    /// The text at `range`, given in UTF-16 offsets from the start. Nil
    /// when it doesn't fall on whole characters' scalars.
    func indices(ofUTF16 range: NSRange) -> Range<Index>? {
        if #available(macOS 26, iOS 26, *) {
            let start = utf16.index(startIndex, offsetBy: range.location)
            let end = utf16.index(start, offsetBy: range.length)
            return start..<end
        }
        let string = String(characters)
        guard let within = Range(range, in: string) else { return nil }
        let scalars = string.unicodeScalars
        let start = unicodeScalars.index(startIndex, offsetBy: scalars.distance(from: scalars.startIndex, to: within.lowerBound))
        let end = unicodeScalars.index(start, offsetBy: scalars.distance(from: within.lowerBound, to: within.upperBound))
        return start..<end
    }
}
