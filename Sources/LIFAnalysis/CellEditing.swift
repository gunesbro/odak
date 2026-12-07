// Cell editing (Odak's own, not CellProfiler): delete, merge, split by a drawn line, add. Ids stay stable —
// an edited cell keeps its id, and every new cell gets max(existing ids) + 1. All work is done inside the
// cells' bounding boxes (memory and time proportional to the cells, not the image).

public enum CellEdit {
    /// The next free id: max(existing) + 1, or 1.
    public static func nextId(_ cells: [CellMask]) -> Int { (cells.map(\.id).max() ?? 0) + 1 }

    /// Removes the cells with the given ids; the others keep their ids and order.
    public static func delete(_ ids: Set<Int>, from cells: [CellMask]) -> [CellMask] {
        cells.filter { !ids.contains($0.id) }
    }

    /// Merges the cells with the given ids into one that keeps the smallest id (and its position). Fewer than two
    /// matching non-empty cells → unchanged.
    public static func merge(_ ids: Set<Int>, in cells: [CellMask]) -> [CellMask] {
        let members = cells.filter { ids.contains($0.id) && $0.area > 0 }
        guard members.count >= 2, let keep = members.map(\.id).min(),
              let first = cells.first(where: { $0.id == keep }) else { return cells }
        var box = members[0].bounds
        for cell in members {
            precondition(cell.width == first.width && cell.height == first.height, "cell masks must have the same size")
            box = PixelRect(minX: min(box.minX, cell.bounds.minX), minY: min(box.minY, cell.bounds.minY),
                            maxX: max(box.maxX, cell.bounds.maxX), maxY: max(box.maxY, cell.bounds.maxY))
        }
        var local = [Bool](repeating: false, count: box.width * box.height)
        for cell in members {
            cell.forEachPixel { x, y in local[(y - box.minY) * box.width + (x - box.minX)] = true }
        }
        let merged = CellMask(id: keep, width: first.width, height: first.height, bounds: box, localBits: local)
        return cells.compactMap { cell in
            if cell.id == keep { return merged }
            return ids.contains(cell.id) ? nil : cell
        }
    }

    /// Splits a cell along a drawn polyline (pixel coordinates).
    ///
    /// The pixels the line passes through are taken out and the rest of the cell is labelled with 8-connectivity
    /// (as segmentation and outlines are). Only parts the line actually separated are split: an 8-connected part
    /// of the cell that the line crosses and that falls into two or more pieces of at least
    /// `max(9 px, 1 % of the cell)`. Smaller pieces and the line's pixels are folded back into a neighbouring
    /// piece. The largest piece keeps the id and position (together with any parts the line did not split); the
    /// other pieces are appended with new ids, largest first. If the line misses the cell or separates nothing,
    /// the cells are returned unchanged.
    public static func split(_ id: Int, byLine line: [(x: Double, y: Double)], in cells: [CellMask]) -> [CellMask] {
        guard let index = cells.firstIndex(where: { $0.id == id }), line.count >= 2 else { return cells }
        let cell = cells[index]
        guard cell.area > 0 else { return cells }
        let box = cell.bounds
        let w = box.width, h = box.height
        let bits = cell.localBits

        // Pixels of the cell the line passes through (dense sampling: a 4-connected chain of pixels).
        var cut = [Bool](repeating: false, count: w * h)
        var anyCut = false
        for k in 0..<(line.count - 1) {
            let a = line[k], b = line[k + 1]
            guard a.x.isFinite, a.y.isFinite, b.x.isFinite, b.y.isFinite else { continue }
            let length = ((b.x - a.x) * (b.x - a.x) + (b.y - a.y) * (b.y - a.y)).squareRoot()
            let steps = max(1, min(1_000_000, Int((length / 0.05).rounded(.up))))
            for s in 0...steps {
                let t = Double(s) / Double(steps)
                let x = a.x + (b.x - a.x) * t - Double(box.minX), y = a.y + (b.y - a.y) * t - Double(box.minY)
                guard x >= 0, y >= 0, x < Double(w), y < Double(h) else { continue }
                let i = Int(y) * w + Int(x)
                if bits[i] {
                    cut[i] = true
                    anyCut = true
                }
            }
        }
        guard anyCut else { return cells }

        let parts = SegLabeling.label(bits, width: w, height: h, eightConnected: true)
        var rest = bits
        for i in 0..<rest.count where cut[i] { rest[i] = false }
        let pieces = SegLabeling.label(rest, width: w, height: h, eightConnected: true)
        guard pieces.count >= 2 else { return cells }

        var pieceArea = [Int](repeating: 0, count: pieces.count + 1)
        var piecePart = [Int](repeating: 0, count: pieces.count + 1)   // the part each piece lies in
        var partCut = [Bool](repeating: false, count: parts.count + 1)
        for i in 0..<(w * h) {
            let piece = Int(pieces.labels[i])
            if piece > 0 {
                pieceArea[piece] += 1
                piecePart[piece] = Int(parts.labels[i])
            }
            if cut[i] { partCut[Int(parts.labels[i])] = true }
        }
        let minPiece = max(9, (cell.area + 99) / 100)
        var bigPerPart = [Int](repeating: 0, count: parts.count + 1)
        for piece in 1...pieces.count where pieceArea[piece] >= minPiece && partCut[piecePart[piece]] {
            bigPerPart[piecePart[piece]] += 1
        }
        let splitParts = Set((1...max(1, parts.count)).filter { $0 <= parts.count && bigPerPart[$0] >= 2 })
        guard !splitParts.isEmpty else { return cells }

        // Group per pixel: big pieces of split parts keep their piece label; the rest of a split part (line
        // pixels, small pieces) grows in from neighbouring big pieces of the same part, in raster passes.
        var group = [Int32](repeating: 0, count: w * h)
        var pending = [Int]()
        for i in 0..<(w * h) where bits[i] && splitParts.contains(Int(parts.labels[i])) {
            let piece = Int(pieces.labels[i])
            if piece > 0 && pieceArea[piece] >= minPiece {
                group[i] = Int32(piece)
            } else {
                pending.append(i)
            }
        }
        let neighbours = [(0, -1), (-1, 0), (1, 0), (0, 1), (-1, -1), (1, -1), (-1, 1), (1, 1)]
        var changed = true
        while changed && !pending.isEmpty {
            changed = false
            var still = [Int]()
            for i in pending {
                let x = i % w, y = i / w
                var assigned: Int32 = 0
                for (dx, dy) in neighbours {
                    let nx = x + dx, ny = y + dy
                    guard nx >= 0, ny >= 0, nx < w, ny < h else { continue }
                    let j = ny * w + nx
                    if group[j] != 0 && parts.labels[j] == parts.labels[i] {
                        assigned = group[j]
                        break
                    }
                }
                if assigned != 0 {
                    group[i] = assigned
                    changed = true
                } else {
                    still.append(i)
                }
            }
            pending = still
        }

        var groupArea = [Int32: Int]()
        for g in group where g != 0 { groupArea[g, default: 0] += 1 }
        let order = groupArea.keys.sorted { (groupArea[$0] ?? 0, -$0) > (groupArea[$1] ?? 0, -$1) }
        guard order.count >= 2 else { return cells }
        let others = Set(order.dropFirst())
        func mask(id: Int, _ keepPixel: (Int) -> Bool) -> CellMask {
            var local = [Bool](repeating: false, count: w * h)
            for i in 0..<(w * h) where bits[i] && keepPixel(i) { local[i] = true }
            return CellMask(id: id, width: cell.width, height: cell.height, bounds: box, localBits: local)
        }
        var result = cells
        // The id keeps the largest piece plus everything not in another piece (unsplit parts, leftovers).
        result[index] = mask(id: id) { !others.contains(group[$0]) }
        var next = nextId(cells)
        for label in order.dropFirst() {
            result.append(mask(id: next) { group[$0] == label })
            next += 1
        }
        return result
    }

    /// Adds a cell (e.g. from `Segmentation.cellFromClick` or `cellFromPolygon`): pixels already in other cells
    /// stay theirs, and the new cell always gets the id max(existing) + 1 (the passed cell's id is ignored).
    /// An empty remainder → unchanged.
    public static func add(_ cell: CellMask, to cells: [CellMask]) -> [CellMask] {
        let box = cell.bounds
        var local = cell.localBits
        for other in cells {
            precondition(other.width == cell.width && other.height == cell.height, "cell masks must have the same size")
            let o = other.bounds
            guard o.minX < box.maxX, box.minX < o.maxX, o.minY < box.maxY, box.minY < o.maxY else { continue }
            for y in max(o.minY, box.minY)..<min(o.maxY, box.maxY) {
                for x in max(o.minX, box.minX)..<min(o.maxX, box.maxX) where other.contains(x: x, y: y) {
                    local[(y - box.minY) * box.width + (x - box.minX)] = false
                }
            }
        }
        guard local.contains(true) else { return cells }
        return cells + [CellMask(id: nextId(cells), width: cell.width, height: cell.height, bounds: box, localBits: local)]
    }
}
