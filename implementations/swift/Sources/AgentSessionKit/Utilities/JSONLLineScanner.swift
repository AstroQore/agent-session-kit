import Foundation

/// Linear-time line walk over an append-only JSONL log.
///
/// Every adapter that reads a whole transcript goes through here rather
/// than splitting the file in memory. Session logs reach hundreds of
/// megabytes, and the naive `String(contentsOf:).split(separator: "\n")`
/// is both quadratic in allocation and holds the entire file resident.
///
/// Bytes come through `SessionLogByteReader`, so a zstd-compressed log
/// (`.jsonl.zst`) walks exactly like a plain one.
public enum JSONLLineScanner {
    /// Bytes read per `read(upToCount:)`. Also the compaction threshold:
    /// the scratch buffer only shifts once a full chunk has been consumed.
    private static let chunkSize = 64 * 1024

    /// Call `body` once per non-empty line, without the trailing newline.
    ///
    /// - Returns: `true` when the file was opened and walked to the end,
    ///   `false` when it could not be opened or a read threw part-way. A
    ///   partial walk still delivers whatever lines it managed to read, so
    ///   callers that care about completeness must check the return value
    ///   rather than the number of lines they saw.
    @discardableResult
    public static func forEachLine(in file: URL, _ body: (Data) -> Void) -> Bool {
        scanLines(in: file, while: { line in body(line); return true })
    }

    /// `forEachLine`, continuing while `body` returns `true`. Stopping
    /// early still counts as a completed walk: `true` means the file opened
    /// and every byte up to the stop was read without error.
    @discardableResult
    public static func scanLines(in file: URL, while body: (Data) -> Bool) -> Bool {
        guard let handle = SessionLogByteReader(url: file) else { return false }
        defer { handle.close() }

        // Linear-time JSONL scan via [UInt8]: walks a single moving cursor
        // and only compacts when the consumed prefix exceeds one chunk. We
        // intentionally avoid Data as the scratch buffer — Data.removeFirst
        // can leave heap-backed storage with a non-zero startIndex, after
        // which 0-based subscripting like `buffer[i]` trips a bounds
        // precondition under release optimization. Array<UInt8>.removeFirst
        // physically shifts bytes and keeps indices 0-based, so this loop
        // is safe and still O(n).
        var buffer: [UInt8] = []
        var lineStart = 0
        var searched = 0
        do {
            while let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty {
                buffer.append(contentsOf: chunk)
                let end = buffer.count
                var i = max(lineStart, searched)
                while i < end {
                    if buffer[i] == 0x0A {
                        if i > lineStart, !body(Data(buffer[lineStart..<i])) {
                            return true
                        }
                        lineStart = i + 1
                    }
                    i += 1
                }
                searched = end
                if lineStart > chunkSize {
                    buffer.removeFirst(lineStart)
                    searched -= lineStart
                    lineStart = 0
                }
            }
            if lineStart < buffer.count {
                let tail = Data(buffer[lineStart..<buffer.count])
                if !tail.isEmpty {
                    _ = body(tail)
                }
            }
            return true
        } catch {
            return false
        }
    }

    /// What a bounded walk did.
    public struct BoundedScan: Sendable, Equatable {
        /// The file opened and every byte up to where the walk stopped was
        /// read without error.
        public let opened: Bool
        /// The walk reached the end of the file (not a budget, not the body).
        public let reachedEnd: Bool
        /// Bytes taken from the file, decompressed for a compressed log.
        public let bytesRead: Int64
        /// Lines longer than `maxLineBytes`, skipped without being buffered.
        public let oversizedLines: Int
    }

    /// `scanLines`, bounded twice: at most `maxBytes` are read from the file,
    /// and a line longer than `maxLineBytes` is skipped as it streams past —
    /// never accumulated — so one huge or newline-free record costs no more
    /// memory than a chunk. A budget that runs out ends the walk at the last
    /// whole line read; what came before it has been delivered.
    @discardableResult
    public static func scanLines(
        in file: URL,
        maxBytes: Int64,
        maxLineBytes: Int,
        while body: (Data) -> Bool
    ) -> BoundedScan {
        guard let handle = SessionLogByteReader(url: file) else {
            return BoundedScan(opened: false, reachedEnd: false, bytesRead: 0, oversizedLines: 0)
        }
        defer { handle.close() }
        var buffer: [UInt8] = []
        var lineStart = 0
        var skipping = false
        var oversized = 0
        var total: Int64 = 0
        // Where the newline search resumes: bytes already searched are not
        // searched again, so a long line costs linear time, not quadratic.
        var searched = 0
        do {
            while total < maxBytes,
                  let chunk = try handle.read(upToCount: Int(min(Int64(chunkSize), maxBytes - total))),
                  !chunk.isEmpty {
                total += Int64(chunk.count)
                buffer.append(contentsOf: chunk)
                var i = max(lineStart, searched)
                while i < buffer.count {
                    if buffer[i] == 0x0A {
                        if skipping {
                            skipping = false
                        } else if i - lineStart > maxLineBytes {
                            oversized += 1
                        } else if i > lineStart, !body(Data(buffer[lineStart..<i])) {
                            return BoundedScan(opened: true, reachedEnd: false, bytesRead: total, oversizedLines: oversized)
                        }
                        lineStart = i + 1
                    }
                    i += 1
                }
                searched = buffer.count
                if !skipping, buffer.count - lineStart > maxLineBytes {
                    skipping = true
                    oversized += 1
                }
                if skipping {
                    buffer.removeAll(keepingCapacity: true)
                    lineStart = 0
                    searched = 0
                } else if lineStart > chunkSize {
                    buffer.removeFirst(lineStart)
                    searched -= lineStart
                    lineStart = 0
                }
            }
            let probe = total < maxBytes ? nil : try handle.read(upToCount: 1)
            let atEnd = total < maxBytes || (probe?.isEmpty ?? true)
            if atEnd, !skipping, lineStart < buffer.count {
                if buffer.count - lineStart > maxLineBytes {
                    oversized += 1
                } else {
                    _ = body(Data(buffer[lineStart..<buffer.count]))
                }
            }
            return BoundedScan(opened: true, reachedEnd: atEnd, bytesRead: total, oversizedLines: oversized)
        } catch {
            return BoundedScan(opened: false, reachedEnd: false, bytesRead: total, oversizedLines: oversized)
        }
    }
}
