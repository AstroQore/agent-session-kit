import Foundation

/// Byte-level head / tail line access for append-only JSONL logs.
///
/// Session metadata only needs the first and last handful of lines of a
/// rollout file. Reading a multi-megabyte transcript to learn its title
/// would make a session list unusable, so files above
/// `wholeFileThreshold` are seeked into instead: the tail window starts
/// at `length - wholeFileThreshold`, and the (almost certainly partial)
/// first line inside that window is discarded.
///
/// Everything works on raw bytes and splits on `0x0A`, which cannot
/// appear inside a multi-byte UTF-8 sequence, so a window boundary can
/// never cut a scalar in half.
///
/// A zstd-compressed log (`.jsonl.zst`) has no seekable tail, so its
/// last lines come from one streaming pass that keeps only the final
/// `count` lines in memory and gives up — returning nothing — once
/// `compressedReadBudget` decompressed bytes have gone by, so metadata
/// extraction stays bounded for a transcript of any size. `fileSize`
/// stays the on-disk (compressed) size.
public enum JSONLHeadTail {
    /// Files at or below this size are read whole.
    public static let wholeFileThreshold: Int64 = 16 * 1024

    /// Most decompressed bytes a tail or line-count pass over a compressed
    /// log will decode before giving up. A tail that needs more is reported
    /// as empty and a count as unknown; callers already fall back (to the
    /// file's modification date, to the "not counted" sentinel). 32 MiB
    /// decodes in well under a second and covers all but the largest
    /// rollouts; past that, bounded work matters more than the last line.
    public static let compressedReadBudget: Int64 = 32 * 1024 * 1024

    /// Bytes a head read asks for at a time.
    static let chunkSize = 16 * 1024

    /// First `count` non-empty lines, reading only as far as needed.
    ///
    /// `maxBytes` caps how much of the file is read at all. A head whose
    /// lines run past it ends at the last complete line inside the budget,
    /// so one enormous (or newline-free) first record cannot pull a whole
    /// transcript into memory to learn a title.
    public static func headLines(url: URL, count: Int, maxBytes: Int? = nil) -> [Data] {
        readHead(url: url, count: count, hardMaxBytes: maxBytes, softMaxBytes: nil, guaranteedCount: 0)
    }

    /// First `count` non-empty lines, of which the first `guaranteedCount`
    /// are read however long they are — what `headLines(url:count:)` with
    /// that count would return — and the rest only while they end inside
    /// `softMaxBytes`. For a metadata pass that must keep its fixed window
    /// and may look a little further for a title, but not into the body of
    /// a long transcript.
    public static func headLines(
        url: URL, count: Int, guaranteedCount: Int, softMaxBytes: Int
    ) -> [Data] {
        readHead(
            url: url, count: count, hardMaxBytes: nil,
            softMaxBytes: softMaxBytes, guaranteedCount: guaranteedCount
        )
    }

    private static func readHead(
        url: URL, count: Int, hardMaxBytes: Int?, softMaxBytes: Int?, guaranteedCount: Int
    ) -> [Data] {
        guard let reader = JSONLHeadReader(url: url) else { return [] }
        defer { reader.close() }
        return reader.lines(
            count: count, guaranteedCount: guaranteedCount,
            hardMaxBytes: hardMaxBytes, softMaxBytes: softMaxBytes
        )
    }

    /// Last `count` non-empty lines.
    ///
    /// Files at or below `wholeFileThreshold` are read whole. Larger
    /// files are seeked to `length - wholeFileThreshold`; the byte just
    /// before that offset decides whether the window opens on a line
    /// boundary or mid-line, and a mid-line opening drops its first
    /// (partial) segment.
    ///
    /// The window is fixed, so a `count` larger than the number of
    /// lines inside `wholeFileThreshold` bytes returns fewer lines than
    /// asked for. That is the point: metadata extraction must stay
    /// bounded no matter how large the transcript grew.
    public static func tailLines(url: URL, count: Int) -> [Data] {
        guard count > 0 else { return [] }
        let size = fileSize(url)
        guard size > 0 else { return [] }
        if SessionLogByteReader.isCompressedName(url.lastPathComponent) {
            return streamedTailLines(url: url, count: count)
        }

        var segments: [Data]
        if size <= wholeFileThreshold {
            guard let whole = readPrefix(url, size: Int(size)) else { return [] }
            segments = splitLines(whole)
        } else {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
            defer { try? handle.close() }
            // Seek one byte early so we can tell a boundary-aligned
            // window from one that opens in the middle of a line.
            let probe = UInt64(size - wholeFileThreshold) - 1
            var read: Data?
            do {
                try handle.seek(toOffset: probe)
                read = try handle.read(upToCount: Int(wholeFileThreshold) + 1)
            } catch {
                return []
            }
            guard let window = read, !window.isEmpty else { return [] }

            if window.first == 0x0A {
                segments = splitLines(Data(window.dropFirst()))
            } else {
                segments = splitLines(window)
                if !segments.isEmpty { segments.removeFirst() }
            }
        }

        segments.removeAll { $0.isEmpty }
        if segments.count > count {
            segments.removeFirst(segments.count - count)
        }
        return segments
    }

    /// Last `count` non-empty lines of a compressed log: one pass through
    /// a fixed ring of `count` slots, so the walk stays O(lines) whatever
    /// `count` is, and memory is those lines plus one read chunk. Empty when
    /// the log does not end within `compressedReadBudget` decompressed
    /// bytes or the stream cannot be read to its end.
    static func streamedTailLines(url: URL, count: Int, budget: Int64 = compressedReadBudget) -> [Data] {
        var ring = [Data](repeating: Data(), count: count)
        var next = 0
        var stored = 0
        var decoded: Int64 = 0
        var overBudget = false
        let completed = JSONLLineScanner.scanLines(in: url, while: { line in
            decoded += Int64(line.count) + 1
            if decoded > budget { overBudget = true; return false }
            ring[next] = line
            next = (next + 1) % count
            if stored < count { stored += 1 }
            return true
        })
        guard completed, !overBudget else { return [] }
        let start = stored < count ? 0 : next
        return (0..<stored).map { ring[(start + $0) % count] }
    }

    /// Non-empty line count, but only for files small enough that a
    /// whole-file read is free. Returns `nil` for anything larger so
    /// callers can record a "not counted" sentinel instead of paying
    /// for a full scan during metadata extraction. The bound is the
    /// on-disk size, so a compressed log is counted while its archive is
    /// small; its decoded output is counted as it streams and capped at
    /// `compressedReadBudget`, since a small archive can expand a lot.
    public static func lineCountIfSmall(url: URL, maxBytes: Int64 = wholeFileThreshold) -> Int? {
        let size = fileSize(url)
        guard size >= 0, size <= maxBytes else { return nil }
        if SessionLogByteReader.isCompressedName(url.lastPathComponent) {
            return streamedLineCount(url: url, budget: compressedReadBudget)
        }
        if size == 0 { return 0 }
        guard let data = readPrefix(url, size: Int(size)) else { return nil }
        var count = 0
        var segmentLength = 0
        for byte in data {
            if byte == 0x0A {
                if segmentLength > 0 { count += 1 }
                segmentLength = 0
            } else {
                segmentLength += 1
            }
        }
        if segmentLength > 0 { count += 1 }
        return count
    }

    private static func readPrefix(_ url: URL, size: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: size)
    }

    /// Non-empty lines of a compressed log, streamed; `nil` past `budget`
    /// decompressed bytes or when the stream cannot be read to its end.
    static func streamedLineCount(url: URL, budget: Int64) -> Int? {
        var count = 0
        var decoded: Int64 = 0
        var overBudget = false
        let completed = JSONLLineScanner.scanLines(in: url, while: { line in
            decoded += Int64(line.count) + 1
            if decoded > budget { overBudget = true; return false }
            count += 1
            return true
        })
        return completed && !overBudget ? count : nil
    }

    public static func fileSize(_ url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return -1
        }
        return (attrs[.size] as? NSNumber)?.int64Value ?? -1
    }

    /// Split on `0x0A`, keeping empty segments so positional decisions
    /// (like "drop the first, partial line") stay accurate.
    private static func splitLines(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var out: [Data] = []
        var start = 0
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x0A {
                out.append(Data(bytes[start..<i]))
                start = i + 1
            }
            i += 1
        }
        if start < bytes.count {
            out.append(Data(bytes[start..<bytes.count]))
        }
        return out
    }
}

/// A head read that can be resumed. Each `lines` call returns the lines
/// after the last one the previous call returned, continuing from bytes
/// already read instead of reading the start of the file again — so a
/// caller can read a small window, inspect it, and only then decide to
/// look further.
///
/// Byte budgets are file offsets counted from the start of the file (the
/// decompressed stream, for a compressed log), not per call.
final class JSONLHeadReader {
    private let handle: SessionLogByteReader
    private var buffer: [UInt8] = []
    /// Start of the first line not yet returned, as an index into `buffer`.
    private var lineStart = 0
    /// Next index into `buffer` not yet scanned for a newline.
    private var scanPosition = 0
    /// Bytes dropped from the front of `buffer`, so `discarded + i` is a
    /// file offset.
    private var discarded = 0
    private var reachedEnd = false
    /// Bytes read from the file so far.
    private(set) var bytesRead = 0

    init?(url: URL) {
        guard let handle = SessionLogByteReader(url: url) else { return nil }
        self.handle = handle
    }

    func close() { handle.close() }

    /// Up to `count` more non-empty lines. The first `guaranteedCount` of
    /// them are read however long they run; the rest only while they end at
    /// or before `softMaxBytes`. Nothing past `hardMaxBytes` is read at all,
    /// and a line it cuts off is dropped.
    func lines(
        count: Int, guaranteedCount: Int = 0, hardMaxBytes: Int? = nil, softMaxBytes: Int? = nil
    ) -> [Data] {
        guard count > 0 else { return [] }
        var out: [Data] = []
        func softSpent() -> Bool {
            out.count >= guaranteedCount && softMaxBytes.map { bytesRead >= $0 } == true
        }
        /// Moves complete lines from `buffer` to `out`; true once this call
        /// has what it came for (or the soft budget ends it).
        func drain() -> Bool {
            while scanPosition < buffer.count {
                if buffer[scanPosition] == 0x0A {
                    if scanPosition > lineStart {
                        if out.count >= guaranteedCount,
                           let softMaxBytes, discarded + scanPosition > softMaxBytes {
                            return true
                        }
                        out.append(Data(buffer[lineStart..<scanPosition]))
                    }
                    lineStart = scanPosition + 1
                    scanPosition += 1
                    if out.count >= count { return true }
                } else {
                    scanPosition += 1
                }
            }
            return false
        }
        do {
            if drain() { return out }
            while out.count < count, !reachedEnd,
                  hardMaxBytes.map({ bytesRead < $0 }) ?? true,
                  !softSpent() {
                let ask = hardMaxBytes.map { min(JSONLHeadTail.chunkSize, $0 - bytesRead) }
                    ?? JSONLHeadTail.chunkSize
                guard let chunk = try handle.read(upToCount: ask), !chunk.isEmpty else {
                    reachedEnd = true
                    break
                }
                bytesRead += chunk.count
                buffer.append(contentsOf: chunk)
                if drain() { return out }
                if lineStart > JSONLHeadTail.chunkSize {
                    buffer.removeFirst(lineStart)
                    discarded += lineStart
                    scanPosition -= lineStart
                    lineStart = 0
                }
            }
            // An unterminated remainder is a whole last line only when the
            // file ended; a spent budget leaves it partial, so it is dropped.
            if out.count < count, reachedEnd, lineStart < buffer.count,
               out.count < guaranteedCount || softMaxBytes.map({ discarded + buffer.count <= $0 }) ?? true {
                out.append(Data(buffer[lineStart..<buffer.count]))
                lineStart = buffer.count
                scanPosition = buffer.count
            }
        } catch {
            return out
        }
        return out
    }
}
