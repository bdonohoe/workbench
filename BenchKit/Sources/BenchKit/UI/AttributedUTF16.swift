import Foundation

// UTF-16 offsets into an AttributedString, which is how text layout and
// NSRange count. `AttributedString.utf16` gives them directly from macOS
// 26; before, they're counted through the text.

extension AttributedString {
    /// Where each of `ranges` is, in UTF-16 offsets from the start. One
    /// pass through the text when they're in order, as runs are.
    func utf16Offsets(of ranges: some Sequence<Range<Index>>) -> [Range<Int>] {
        func count(_ from: Index, _ to: Index) -> Int {
            if #available(macOS 26, iOS 26, *) { return utf16.distance(from: from, to: to) }
            return String(self[from..<to].characters).utf16.count
        }
        var at = startIndex, offset = 0
        return ranges.map { range in
            if range.lowerBound < at { (at, offset) = (startIndex, 0) }
            let start = offset + count(at, range.lowerBound)
            let end = start + count(range.lowerBound, range.upperBound)
            (at, offset) = (range.upperBound, end)
            return start..<end
        }
    }

    /// The text at `range`, given in unicode scalars from the start.
    func indices(ofScalars range: Range<Int>) -> Range<Index> {
        let start = unicodeScalars.index(startIndex, offsetBy: range.lowerBound)
        return start..<unicodeScalars.index(start, offsetBy: range.count)
    }
}

extension String {
    /// `ranges` of UTF-16 offsets, counted in unicode scalars instead,
    /// which an AttributedString can find before macOS 26. Nil for one
    /// that splits a scalar. One pass when they're in order.
    func scalarOffsets(ofUTF16 ranges: [NSRange]) -> [Range<Int>?] {
        var at = startIndex, utf16At = 0, scalarAt = 0
        return ranges.map { range in
            if range.location < utf16At { (at, utf16At, scalarAt) = (startIndex, 0, 0) }
            guard let lower = utf16.index(at, offsetBy: range.location - utf16At, limitedBy: endIndex),
                  let upper = utf16.index(lower, offsetBy: range.length, limitedBy: endIndex),
                  lower.samePosition(in: unicodeScalars) != nil, upper.samePosition(in: unicodeScalars) != nil else { return nil }
            let start = scalarAt + unicodeScalars.distance(from: at, to: lower)
            let end = start + unicodeScalars.distance(from: lower, to: upper)
            (at, utf16At, scalarAt) = (upper, range.location + range.length, end)
            return start..<end
        }
    }
}
