import CoreGraphics

/// Cuts a tall picture into pieces for sending: pieces about equal in height (1560 px with a 1500 limit gives
/// 2 × 780, not 1500 + 60), each cut moved to a quiet row nearby, so it falls between lines or messages
/// instead of through the text.
public enum Slicer {
    /// Cut rows, counted from the top, sorted, strictly inside 1..<height. Empty when the picture fits in one piece.
    /// `maxPiece` is a soft limit: a cut may move up to 8 % of a piece (120 px at most) to find a gap.
    public static func cuts(_ image: CGImage, maxPiece: Int) -> [Int] {
        let h = image.height
        guard maxPiece > 0, h > maxPiece, let busy = rowBusyness(image) else { return [] }
        let n = Int((Double(h) / Double(maxPiece)).rounded(.up))
        let avg = Double(h) / Double(n)
        let reach = max(8, Int(min(avg * 0.08, 120)))
        var cuts: [Int] = []
        for k in 1..<n {
            let ideal = Int((avg * Double(k)).rounded())
            let lo = max((cuts.last ?? 0) + 1, ideal - reach), hi = min(h - 1, ideal + reach)
            cuts.append(lo <= hi ? best(busy, lo, hi, ideal, reach) : min(max(1, ideal), h - 1))
        }
        return cuts
    }

    /// The cut in [lo, hi] (a cut at y separates rows y-1 and y) in the middle of the widest quiet band, with
    /// distance from `ideal` counted against it: a gap between messages beats a gap between two lines of text.
    static func best(_ busy: [Int], _ lo: Int, _ hi: Int, _ ideal: Int, _ reach: Int) -> Int {
        let quiet = { (y: Int) in max(busy[y - 1], busy[y]) }
        var floor = Int.max
        for y in lo...hi { floor = min(floor, quiet(y)) }
        // Constant edges (a scrollbar, a sidebar border) count in every row: "quiet" is relative to the calmest one.
        let limit = floor + max(1, floor / 5)
        var bestY = ideal, bestScore = -Double.infinity
        var y = lo
        while y <= hi {
            guard quiet(y) <= limit else { y += 1; continue }
            var end = y
            while end + 1 <= hi && quiet(end + 1) <= limit { end += 1 }
            let mid = (y + end) / 2
            let score = Double(min(end - y + 1, 30)) - 60 * Double(abs(mid - ideal)) / Double(reach)
            if score > bestScore { bestScore = score; bestY = mid }
            y = end + 1
        }
        return bestY
    }

    /// For every row: how many sharp brightness steps it has across (text and edges make many, a gap none).
    static func rowBusyness(_ image: CGImage) -> [Int]? {
        let w = min(image.width, 600), h = image.height
        guard w > 1, h > 0,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let data = ctx.data else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = data.bindMemory(to: UInt8.self, capacity: w * h)
        var busy = [Int](repeating: 0, count: h)
        for row in 0..<h {   // the bitmap's first row in memory is the top of the picture
            let p = px + row * w
            var n = 0
            for x in 1..<w where abs(Int(p[x]) - Int(p[x - 1])) > 10 { n += 1 }
            busy[row] = n
        }
        return busy
    }
}
