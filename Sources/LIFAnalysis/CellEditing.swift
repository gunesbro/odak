// Cell editing (Odak's own, not CellProfiler): delete, merge, split by a drawn line, add. Ids stay stable —
// an edited cell keeps its id, and every new cell gets max(existing ids) + 1.

public enum CellEdit {
    /// The next free id: max(existing) + 1, or 1.
    public static func nextId(_ cells: [CellMask]) -> Int { (cells.map(\.id).max() ?? 0) + 1 }

    /// Removes the cells with the given ids; the others keep their ids and order.
    public static func delete(_ ids: Set<Int>, from cells: [CellMask]) -> [CellMask] {
        cells.filter { !ids.contains($0.id) }
    }

    /// Merges the cells with the given ids into one that keeps the smallest id (and its position). Fewer than two
    /// matching cells → unchanged.
    public static func merge(_ ids: Set<Int>, in cells: [CellMask]) -> [CellMask] {
        let members = cells.filter { ids.contains($0.id) }
        guard members.count >= 2, let keep = members.map(\.id).min(),
              let first = cells.first(where: { $0.id == keep }) else { return cells }
        var bits = first.bits
        for cell in members {
            precondition(cell.width == first.width && cell.height == first.height, "cell masks must have the same size")
            for i in 0..<bits.count where cell.bits[i] { bits[i] = true }
        }
        let merged = CellMask(id: keep, width: first.width, height: first.height, bits: bits)
        return cells.compactMap { cell in
            if cell.id == keep { return merged }
            return ids.contains(cell.id) ? nil : cell
        }
    }

    /// Splits a cell along a drawn polyline (pixel coordinates). The line's pixels are removed, the rest falls
    /// into 4-connected pieces; the largest piece keeps the id and position, the others are appended with new
    /// ids (largest first), and the line's pixels go back to an adjacent piece. A line that does not cut the
    /// cell into at least two pieces → unchanged.
    public static func split(_ id: Int, byLine line: [(x: Double, y: Double)], in cells: [CellMask]) -> [CellMask] {
        guard let index = cells.firstIndex(where: { $0.id == id }), line.count >= 2 else { return cells }
        let cell = cells[index]
        let width = cell.width, height = cell.height
        var cut = [Bool](repeating: false, count: width * height)
        for k in 0..<(line.count - 1) {
            let a = line[k], b = line[k + 1]
            guard a.x.isFinite, a.y.isFinite, b.x.isFinite, b.y.isFinite else { continue }
            let length = ((b.x - a.x) * (b.x - a.x) + (b.y - a.y) * (b.y - a.y)).squareRoot()
            let steps = max(1, min(1_000_000, Int((length / 0.05).rounded(.up))))
            for s in 0...steps {
                let t = Double(s) / Double(steps)
                let x = a.x + (b.x - a.x) * t, y = a.y + (b.y - a.y) * t
                guard x >= 0, y >= 0, x < Double(width), y < Double(height) else { continue }
                let i = Int(y) * width + Int(x)
                if cell.bits[i] { cut[i] = true }
            }
        }
        var rest = cell.bits
        for i in 0..<rest.count where cut[i] { rest[i] = false }
        let labeled = SegLabeling.label(rest, width: width, height: height, eightConnected: false)
        var pieces = labeled.labels
        let count = labeled.count
        guard count >= 2 else { return cells }

        // Give the line's pixels to an adjacent piece (raster passes until stable; 8-neighbours as a fallback).
        var pending = (0..<cut.count).filter { cut[$0] }
        for useDiagonals in [false, true] {
            var changed = true
            while changed && !pending.isEmpty {
                changed = false
                var still = [Int]()
                for i in pending {
                    let x = i % width, y = i / width
                    var neighbours = [(0, -1), (-1, 0), (1, 0), (0, 1)]
                    if useDiagonals { neighbours += [(-1, -1), (1, -1), (-1, 1), (1, 1)] }
                    var assigned: Int32 = 0
                    for (dx, dy) in neighbours {
                        let nx = x + dx, ny = y + dy
                        guard nx >= 0, ny >= 0, nx < width, ny < height else { continue }
                        let l = pieces[ny * width + nx]
                        if l != 0 {
                            assigned = l
                            break
                        }
                    }
                    if assigned != 0 {
                        pieces[i] = assigned
                        changed = true
                    } else {
                        still.append(i)
                    }
                }
                pending = still
            }
        }

        var areas = [Int](repeating: 0, count: count + 1)
        for l in pieces where l > 0 { areas[Int(l)] += 1 }
        let order = (1...count).sorted { areas[$0] != areas[$1] ? areas[$0] > areas[$1] : $0 < $1 }
        var result = cells
        result[index] = CellMask(id: id, width: width, height: height, bits: pieces.map { Int($0) == order[0] })
        var next = nextId(cells)
        for label in order.dropFirst() {
            result.append(CellMask(id: next, width: width, height: height, bits: pieces.map { Int($0) == label }))
            next += 1
        }
        return result
    }

    /// Adds a cell (e.g. from `Segmentation.cellFromClick` or `cellFromPolygon`): pixels already in other cells
    /// stay theirs, and the new cell gets the id max(existing) + 1. An empty remainder → unchanged.
    public static func add(_ cell: CellMask, to cells: [CellMask]) -> [CellMask] {
        var bits = cell.bits
        for other in cells {
            precondition(other.width == cell.width && other.height == cell.height, "cell masks must have the same size")
            for i in 0..<bits.count where other.bits[i] { bits[i] = false }
        }
        guard bits.contains(true) else { return cells }
        return cells + [CellMask(id: nextId(cells), width: cell.width, height: cell.height, bits: bits)]
    }
}
