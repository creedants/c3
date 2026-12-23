#if C3_BLOOD
import C3Blood
#endif
import Foundation

/// Match a stroke to the path through a word's key centers, independently of
/// typing speed. Bucket by endpoints so only nearby words need resampling.
public struct SwipeLexicon: Sendable {
    private struct Word: Sendable {
        let text: String
        let letters: [Character]
        let penalty: Double
    }
    private let buckets: [Character: [Character: [Word]]]

    public init(words: String) {
        var index = [Character: [Character: [Word]]]()
        for (rank, line) in words.split(whereSeparator: \.isWhitespace).enumerated() {
            var letters = [Character]()
            for letter in line where letter != letters.last { letters.append(letter) }
            guard letters.count > 1, let first = letters.first, let last = letters.last else { continue }
            let word = Word(text: String(line), letters: letters, penalty: 0.012 * log1p(Double(rank)))
            index[first, default: [:]][last, default: []].append(word)
        }
        buckets = index
    }

    public func match(_ stroke: [CGPoint], centers: [Character: CGPoint], unit: CGFloat) -> String? {
        guard unit > 0, let first = stroke.first, let last = stroke.last,
              let trace = Self.sample(stroke), trace.length > unit * 0.55 else { return nil }
        func neighbors(_ point: CGPoint) -> [(Character, CGFloat)] {
            centers.compactMap { letter, center in
                let d = hypot(center.x - point.x, center.y - point.y) / unit
                return d < 1.05 ? (letter, d) : nil
            }.sorted { $0.1 < $1.1 }.prefix(3).map { $0 }
        }
        let ends = neighbors(last)
        var best = 1.05
        var answer: String?
        for (start, a) in neighbors(first) {
            guard let group = buckets[start] else { continue }
            for (end, b) in ends {
                guard let words = group[end] else { continue }
                for word in words {
                    let path = word.letters.compactMap { centers[$0] }
                    guard path.count == word.letters.count, let model = Self.sample(path) else { continue }
                    let ratio = Double(trace.length / model.length)
                    guard ratio > 0.42, ratio < 2.1 else { continue }
                    var error: CGFloat = 0
                    for (p, q) in zip(trace.points, model.points) {
                        error += hypot(p.x - q.x, p.y - q.y)
                    }
                    let score = Double(error / (unit * CGFloat(trace.points.count))) +
                        Double(a + b) * 0.18 + abs(log(ratio)) * 0.23 + word.penalty
                    if score < best { best = score; answer = word.text }
                }
            }
        }
        return answer
    }

    private static func sample(_ points: [CGPoint]) -> (length: CGFloat, points: [CGPoint])? {
#if C3_BLOOD
        var result = [CGPoint](repeating: .zero, count: 21)
        let value = points.withUnsafeBytes { input in
            result.withUnsafeMutableBytes { output in
                c3_resample(input.bindMemory(to: Double.self).baseAddress, input.count / 8,
                          output.bindMemory(to: Double.self).baseAddress, output.count / 8)
            }
        }
        return value > 0 ? (CGFloat(value), result) : nil
#else
        guard points.count >= 2 else { return nil }
        var lengths: [CGFloat] = [0]
        for (a,b) in zip(points, points.dropFirst()) {
            lengths.append(lengths.last! + hypot(b.x - a.x, b.y - a.y))
        }
        guard let total = lengths.last, total > 0, total.isFinite else { return nil }
        var result = [CGPoint]()
        var i = 1
        for n in 0...20 {
            let distance = total * CGFloat(n) / 20
            while i < points.count - 1 && lengths[i] < distance { i += 1 }
            let t = (distance - lengths[i-1]) / max(0.0001, lengths[i] - lengths[i-1])
            let a = points[i-1], b = points[i]
            result.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
        }
        return (total, result)
#endif
    }
}

/// Display-only smoothing. Walk backwards from the fingertip in even spatial
/// steps so slow turns and dense touch samples don't produce sharp corners.
public enum SwipeTrail {
    public static func points(_ touches: [CGPoint]) -> [CGPoint] {
#if C3_BLOOD
        var result = [CGPoint](repeating: .zero, count: 19)
        let value = touches.withUnsafeBytes { input in
            result.withUnsafeMutableBytes { output in
                c3_trail(input.bindMemory(to: Double.self).baseAddress, input.count / 8,
                          output.bindMemory(to: Double.self).baseAddress, output.count / 8)
            }
        }
        return result.prefix(Int(value)).reversed()
#else
        guard let tip = touches.last else { return [] }
        let spacing: CGFloat = 12
        var samples = [tip]
        var start = tip
        var remaining = spacing
        for end in touches.dropLast().reversed() {
            var length = hypot(end.x - start.x, end.y - start.y)
            while length >= remaining && samples.count < 19 {
                let t = remaining / length
                start = CGPoint(x: start.x + (end.x - start.x) * t,
                                y: start.y + (end.y - start.y) * t)
                samples.append(start)
                length -= remaining
                remaining = spacing
            }
            if samples.count == 19 { break }
            remaining -= length
            start = end
        }
        if samples.count < 19, remaining < spacing - 0.5 { samples.append(start) }
        var rounded = samples
        for i in samples.indices.dropFirst().dropLast() {
            let a = samples[i - 1], b = samples[i], c = samples[i + 1]
            rounded[i] = CGPoint(x: (a.x + 2 * b.x + c.x) / 4, y: (a.y + 2 * b.y + c.y) / 4)
        }
        return rounded.reversed()
#endif
    }
}
