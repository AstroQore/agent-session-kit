import Foundation
import SQLite3

/// Reads token-usage records out of an AntiGravity IDE conversation
/// database. Each `.db` file under `~/.gemini/antigravity/conversations/`
/// is a tiny SQLite store with one row per model turn in
/// `gen_metadata.data` — a protobuf blob.
///
/// The blob's shape was reverse-engineered against AntiGravity 2025
/// builds with `protoc --decode_raw`; the fields we read live at:
///
///   - `1.4.1` — the model enum the usage belongs to
///   - `1.4.2` — this request's fresh input: the prompt *less* what was
///     read from the cache
///   - `1.4.3` — this request's **total** output, thinking included
///     (`1.4.9 + 1.4.10`)
///   - `1.4.4` — cache-creation tokens, by the reference readers' naming;
///     zero in every record examined, so unverified
///   - `1.4.5` — cache-read tokens **for this request**. Not a running
///     pool: it falls back to 0 when a request misses the cache, so it must
///     never be differenced across turns
///   - `1.4.9` — the reasoning ("thinking") part of `1.4.3`
///   - `1.4.10` — the visible part of `1.4.3`
///
///   Checked against agy's own per-step `transcript_full.jsonl`
///   (`input_tokens`, `cache_read_tokens`, `output_tokens`) for the same
///   conversations: `1.4.2`, `1.4.5`, `1.4.3` equal them step for step, and
///   `1.4.9 + 1.4.10 == 1.4.3` on every record. Earlier versions of this
///   comment called `1.4.5` a cumulative pool and `1.4.10` "tool tokens";
///   both readings were wrong, and adding `1.4.9` and `1.4.10` to `1.4.3`
///   counts the output twice.
///   - `1.4.11` — the upstream request id (string), useful as a
///     dedupe key in the scan cache
///   - `1.9.4.1` / `1.9.4.2` — seconds + nanoseconds of the wall
///     clock when the turn started. agy CLI builds from ~1.1.18
///     (2026-08) stopped writing this block: `1.9.2` becomes a
///     `UInt64.max` sentinel and the turn's clock moves to `1.9.10`
///   - `1.9.10.1` — milliseconds elapsed since the conversation's own
///     start, monotonically increasing within a trajectory. The
///     absolute base lives in the same store: table
///     `trajectory_metadata_blob`, protobuf path `2.1` (epoch
///     seconds), read by ``trajectoryBaseDate(at:)``
///   - `1.19` — routed model alias, e.g. `gemini-default`
///   - `1.20["model_enum"]` — internal model id, e.g.
///     `MODEL_PLACEHOLDER_M84`
///   - `1.21` — precise human label, e.g. `Gemini 3.5 Flash (High)`
///
/// Unknown fields are ignored. Missing fields default to 0 / nil so
/// callers never have to special-case a turn whose blob is short on
/// detail.
public enum AntigravityGenMetadataReader {
    public struct Turn: Sendable, Equatable {
        public let date: Date
        /// Fresh input for this request: the prompt less the cache read.
        public let inputTokens: Int
        /// The whole output of this request, reasoning included. Bill this;
        /// do not add `reasoningTokens` or `visibleOutputTokens` to it.
        public let outputTokens: Int
        /// Tokens read from the cache by this request alone (`1.4.5`). Sum it
        /// per request; never difference it across turns.
        public let cacheReadTokens: Int
        /// Cache-creation tokens (`1.4.4`), as the reference readers name the
        /// field. Zero in every record examined, so the meaning is unverified.
        public let cacheCreationTokens: Int
        /// The reasoning part of `outputTokens` (`1.4.9`).
        public let reasoningTokens: Int
        /// The visible part of `outputTokens` (`1.4.10`).
        public let visibleOutputTokens: Int
        public let requestId: String?
        public let model: String?
        /// Field-19 router alias retained as a safe display/pricing fallback
        /// while an opaque field-20 model enum has no learned label.
        public let routedModel: String?

        public init(
            date: Date,
            inputTokens: Int,
            outputTokens: Int,
            cacheReadTokens: Int,
            cacheCreationTokens: Int = 0,
            reasoningTokens: Int,
            visibleOutputTokens: Int,
            requestId: String?,
            model: String? = nil,
            routedModel: String? = nil
        ) {
            self.date = date
            self.inputTokens = inputTokens
            self.outputTokens = outputTokens
            self.cacheReadTokens = cacheReadTokens
            self.cacheCreationTokens = cacheCreationTokens
            self.reasoningTokens = reasoningTokens
            self.visibleOutputTokens = visibleOutputTokens
            self.requestId = requestId
            self.model = model
            self.routedModel = routedModel
        }

        @available(*, deprecated, renamed: "init(date:inputTokens:outputTokens:cacheReadTokens:cacheCreationTokens:reasoningTokens:visibleOutputTokens:requestId:model:routedModel:)")
        public init(
            date: Date,
            inputTokens: Int,
            outputTokens: Int,
            cumulativeCacheReadTokens: Int,
            thoughtsTokens: Int,
            toolTokens: Int,
            requestId: String?,
            model: String? = nil,
            routedModel: String? = nil
        ) {
            self.init(
                date: date, inputTokens: inputTokens, outputTokens: outputTokens,
                cacheReadTokens: cumulativeCacheReadTokens, reasoningTokens: thoughtsTokens,
                visibleOutputTokens: toolTokens, requestId: requestId, model: model, routedModel: routedModel
            )
        }

        /// The same per-request value as `cacheReadTokens`; it was never a
        /// running total. Differencing it across turns under-counts.
        @available(*, deprecated, renamed: "cacheReadTokens",
                   message: "Per-request cache read, not a running total: sum it, never difference it.")
        public var cumulativeCacheReadTokens: Int { cacheReadTokens }

        /// Already inside `outputTokens`; adding it counts reasoning twice.
        @available(*, deprecated, renamed: "reasoningTokens",
                   message: "Already included in outputTokens; do not add it.")
        public var thoughtsTokens: Int { reasoningTokens }

        /// Not tool tokens: the visible output, already inside `outputTokens`.
        @available(*, deprecated, renamed: "visibleOutputTokens",
                   message: "The visible part of outputTokens, not tool tokens; do not add it.")
        public var toolTokens: Int { visibleOutputTokens }
    }

    public enum ReadError: Error, Sendable {
        case openDatabase
        case prepareStatement
        case stepStatement
    }

    /// Open the SQLite database in read-only mode, walk the
    /// `gen_metadata` table in row-order, and decode each blob's
    /// turn-usage fields. Errors at any step return an empty array
    /// rather than throwing — a malformed database shouldn't sink
    /// the rest of the scan.
    public static func readGenMetadata(at file: URL) -> [Turn] {
        switch readGenMetadataResult(at: file) {
        case let .success(turns):
            return turns
        case .failure:
            return []
        }
    }

    /// Result-bearing variant used by cache migrations, where a valid empty
    /// database must be distinguished from a temporary SQLite read failure.
    public static func readGenMetadataResult(at file: URL) -> Result<[Turn], ReadError> {
        let path = file.path
        var db: OpaquePointer? = nil
        let openFlags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_URI
        let uri = "file:\(path)?immutable=1"
        guard sqlite3_open_v2(uri, &db, openFlags, nil) == SQLITE_OK, let db else {
            if db != nil { sqlite3_close_v2(db) }
            return .failure(.openDatabase)
        }
        defer { sqlite3_close_v2(db) }

        // Turns written by agy >= ~1.1.18 carry only an elapsed offset; the
        // wall clock they are relative to sits in a sibling table. Read it
        // once so those rows decode with real dates. `nil` (older store, or
        // the table is missing) simply keeps the strict absolute-only path.
        let baseDate = trajectoryBaseDate(db: db)

        var statement: OpaquePointer? = nil
        let sql = "SELECT idx, data FROM gen_metadata ORDER BY idx"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            if statement != nil { sqlite3_finalize(statement) }
            return .failure(.prepareStatement)
        }
        defer { sqlite3_finalize(statement) }

        var turns: [Turn] = []
        var stepResult = sqlite3_step(statement)
        while stepResult == SQLITE_ROW {
            if let raw = sqlite3_column_blob(statement, 1) {
                let length = Int(sqlite3_column_bytes(statement, 1))
                if length > 0 {
                    let blob = Data(bytes: raw, count: length)
                    if let turn = decodeTurn(blob: blob, baseDate: baseDate) {
                        turns.append(turn)
                    }
                }
            }
            stepResult = sqlite3_step(statement)
        }
        guard stepResult == SQLITE_DONE else {
            return .failure(.stepStatement)
        }
        return .success(turns)
    }

    // MARK: - The trajectory's own clock

    /// The conversation's start time, from the store's
    /// `trajectory_metadata_blob` table (protobuf path `2.1`, epoch
    /// seconds). This is the base the relative per-turn offsets that
    /// agy >= ~1.1.18 writes are measured from. `nil` when the table,
    /// the row, or the field is absent.
    public static func trajectoryBaseDate(at file: URL) -> Date? {
        let path = file.path
        var db: OpaquePointer? = nil
        let openFlags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_URI
        let uri = "file:\(path)?immutable=1"
        guard sqlite3_open_v2(uri, &db, openFlags, nil) == SQLITE_OK, let db else {
            if db != nil { sqlite3_close_v2(db) }
            return nil
        }
        defer { sqlite3_close_v2(db) }
        return trajectoryBaseDate(db: db)
    }

    /// Same lookup over a connection the caller already holds. Total: any
    /// missing table, row, or field answers `nil` rather than failing the
    /// read that asked.
    static func trajectoryBaseDate(db: OpaquePointer) -> Date? {
        var statement: OpaquePointer? = nil
        let sql = "SELECT data FROM trajectory_metadata_blob ORDER BY id LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            if statement != nil { sqlite3_finalize(statement) }
            return nil
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let raw = sqlite3_column_blob(statement, 0)
        else { return nil }
        let length = Int(sqlite3_column_bytes(statement, 0))
        guard length > 0 else { return nil }
        return decodeTrajectoryBase(blob: Data(bytes: raw, count: length))
    }

    /// `trajectory_metadata_blob.data` → the Timestamp at path `2`.
    static func decodeTrajectoryBase(blob: Data) -> Date? {
        let bytes = [UInt8](blob)
        guard let timeBlock = extractLengthDelimited(bytes: bytes, fieldNumber: 2),
              let seconds = extractVarint(bytes: timeBlock, fieldNumber: 1),
              seconds > 0
        else { return nil }
        let nanos = extractVarint(bytes: timeBlock, fieldNumber: 2) ?? 0
        return Date(timeIntervalSince1970: TimeInterval(seconds) + TimeInterval(nanos) / 1_000_000_000)
    }

    // MARK: - Blob decoding

    /// Decode a turn whose date must be written *in* the blob. A record with
    /// only a relative offset (agy >= ~1.1.18) answers `nil` here — without
    /// the trajectory's base clock the offset cannot be placed in a day.
    /// Callers holding the store should prefer ``decodeTurn(blob:baseDate:)``
    /// with ``trajectoryBaseDate(at:)``.
    public static func decodeTurn(blob: Data) -> Turn? {
        decodeTurn(blob: blob, baseDate: nil)
    }

    /// Decode a turn, resolving its clock in order: the absolute wall time at
    /// `1.9.4` when present, else `baseDate` plus the elapsed-milliseconds
    /// offset at `1.9.10.1`. Still `nil` when neither resolves — an undatable
    /// usage row cannot be billed to a day.
    public static func decodeTurn(blob: Data, baseDate: Date?) -> Turn? {
        let bytes = [UInt8](blob)
        guard let outer = extractLengthDelimited(bytes: bytes, fieldNumber: 1) else { return nil }

        let usage = extractLengthDelimited(bytes: outer, fieldNumber: 4) ?? []
        let system = extractLengthDelimited(bytes: outer, fieldNumber: 9) ?? []
        let timeBlock = extractLengthDelimited(bytes: system, fieldNumber: 4) ?? []

        let input = Int(extractVarint(bytes: usage, fieldNumber: 2) ?? 0)
        let output = Int(extractVarint(bytes: usage, fieldNumber: 3) ?? 0)
        let cacheCreation = Int(extractVarint(bytes: usage, fieldNumber: 4) ?? 0)
        let cacheRead = Int(extractVarint(bytes: usage, fieldNumber: 5) ?? 0)
        let reasoning = Int(extractVarint(bytes: usage, fieldNumber: 9) ?? 0)
        let visible = Int(extractVarint(bytes: usage, fieldNumber: 10) ?? 0)
        // `1.4.3` is the total; a record that left it out still has its parts.
        let total = max(output, reasoning + visible)
        let requestId = extractString(bytes: usage, fieldNumber: 11)
        // Field 19 is only the routed alias in recent AntiGravity builds
        // (`gemini-default`, `gemini-3.6-flash`, ...). The same turn also
        // carries the precise model label in field 21 and, when that label is
        // absent, an internal model enum in the repeated field-20 metadata.
        // Prefer those values so cost ranking and pricing reflect the model
        // that actually served the turn instead of the router alias.
        let names = modelNames(outer: outer)
        let routedModel = names.routed
        let modelEnum = names.modelEnum
        let modelLabel = names.label
        let model = modelLabel ?? modelEnum ?? routedModel

        let date: Date
        if let seconds = extractVarint(bytes: timeBlock, fieldNumber: 1) {
            let nanos = extractVarint(bytes: timeBlock, fieldNumber: 2) ?? 0
            date = Date(timeIntervalSince1970: TimeInterval(seconds) + TimeInterval(nanos) / 1_000_000_000)
        } else if let baseDate,
                  let relative = extractLengthDelimited(bytes: system, fieldNumber: 10) {
            // proto3 elides a zero, so a present relative block whose field 1
            // is missing is the trajectory's first instant, not a gap.
            let elapsedMilliseconds = extractVarint(bytes: relative, fieldNumber: 1) ?? 0
            date = baseDate.addingTimeInterval(TimeInterval(elapsedMilliseconds) / 1_000)
        } else {
            return nil
        }

        return Turn(
            date: date,
            inputTokens: input,
            outputTokens: total,
            cacheReadTokens: cacheRead,
            cacheCreationTokens: cacheCreation,
            reasoningTokens: reasoning,
            visibleOutputTokens: visible,
            requestId: requestId,
            model: model,
            routedModel: modelLabel == nil && modelEnum != nil ? routedModel : nil
        )
    }

    // MARK: - The model, on its own

    /// The three names a turn can carry for the model that served it.
    public struct ModelNames: Sendable, Equatable {
        /// Field 21 — the label a person reads, e.g. `Gemini 3.5 Flash (High)`.
        public let label: String?
        /// Field 20's `model_enum` — precise, internal, e.g.
        /// `MODEL_PLACEHOLDER_M298`.
        public let modelEnum: String?
        /// Field 19 — the router alias, e.g. `gemini-3.7-flash`.
        public let routed: String?

        /// The most human-readable of the three: the label, else the router
        /// alias, else the internal enum.
        ///
        /// Deliberately not ``Turn/model``'s order. That one is a pricing
        /// answer and prefers the enum, because the enum names exactly one
        /// model where an alias names whatever the router picked. This one is
        /// what a session list puts on a row, and `MODEL_PLACEHOLDER_M298`
        /// tells a reader less than `gemini-3.7-flash` does.
        public var display: String? { label ?? routed ?? modelEnum }
    }

    /// The model a `gen_metadata` blob names, without needing the rest of the
    /// turn to decode.
    ///
    /// ``decodeTurn(blob:)`` answers `nil` for a record it cannot place on a
    /// wall clock. AntiGravity builds from 2026-08 (agy ~1.1.18) moved the
    /// per-turn clock to a relative offset — ``decodeTurn(blob:baseDate:)``
    /// with ``trajectoryBaseDate(at:)`` recovers those — but `1.19` and
    /// `1.20["model_enum"]` name the model either way. A caller that only
    /// wants to say what a session is running on should ask this, not a
    /// turn.
    public static func modelNames(blob: Data) -> ModelNames {
        let bytes = [UInt8](blob)
        guard let outer = extractLengthDelimited(bytes: bytes, fieldNumber: 1) else {
            return ModelNames(label: nil, modelEnum: nil, routed: nil)
        }
        return modelNames(outer: outer)
    }

    static func modelNames(outer: [UInt8]) -> ModelNames {
        ModelNames(
            label: normalized(extractString(bytes: outer, fieldNumber: 21)),
            modelEnum: normalized(extractMetadataValue(
                bytes: outer, fieldNumber: 20, key: "model_enum")),
            routed: normalized(extractString(bytes: outer, fieldNumber: 19))
        )
    }

    // MARK: - Protobuf raw scanner
    //
    // Path-based readers. Each `extract…` walks the byte stream
    // looking for the requested field number and returns the
    // *first* value of the matching wire type. AntiGravity's
    // schema doesn't repeat the fields we care about, so first-match
    // is the right semantics.

    static func extractLengthDelimited(bytes: [UInt8], fieldNumber: UInt64) -> [UInt8]? {
        var index = 0
        while let (number, wireType) = readTag(bytes: bytes, index: &index) {
            switch wireType {
            case 0:
                _ = readVarint(bytes: bytes, index: &index)
            case 1:
                guard index + 8 <= bytes.count else { return nil }
                index += 8
            case 2:
                guard let length = readVarint(bytes: bytes, index: &index) else { return nil }
                let end = index + Int(length)
                guard end <= bytes.count else { return nil }
                if number == fieldNumber {
                    return Array(bytes[index..<end])
                }
                index = end
            case 5:
                guard index + 4 <= bytes.count else { return nil }
                index += 4
            default:
                return nil
            }
        }
        return nil
    }

    static func extractVarint(bytes: [UInt8], fieldNumber: UInt64) -> UInt64? {
        var index = 0
        while let (number, wireType) = readTag(bytes: bytes, index: &index) {
            switch wireType {
            case 0:
                let value = readVarint(bytes: bytes, index: &index)
                if number == fieldNumber { return value }
            case 1:
                guard index + 8 <= bytes.count else { return nil }
                index += 8
            case 2:
                guard let length = readVarint(bytes: bytes, index: &index) else { return nil }
                let end = index + Int(length)
                guard end <= bytes.count else { return nil }
                index = end
            case 5:
                guard index + 4 <= bytes.count else { return nil }
                index += 4
            default:
                return nil
            }
        }
        return nil
    }

    static func extractString(bytes: [UInt8], fieldNumber: UInt64) -> String? {
        guard let payload = extractLengthDelimited(bytes: bytes, fieldNumber: fieldNumber) else {
            return nil
        }
        return String(bytes: payload, encoding: .utf8)
    }

    /// Read a string value from AntiGravity's repeated key/value metadata
    /// entries. Each entry is a length-delimited message whose field 1 is the
    /// key and field 2 is the value.
    static func extractMetadataValue(
        bytes: [UInt8],
        fieldNumber: UInt64,
        key: String
    ) -> String? {
        for payload in extractLengthDelimitedValues(bytes: bytes, fieldNumber: fieldNumber) {
            guard extractString(bytes: payload, fieldNumber: 1) == key else { continue }
            return extractString(bytes: payload, fieldNumber: 2)
        }
        return nil
    }

    private static func extractLengthDelimitedValues(
        bytes: [UInt8],
        fieldNumber: UInt64
    ) -> [[UInt8]] {
        var values: [[UInt8]] = []
        var index = 0
        while let (number, wireType) = readTag(bytes: bytes, index: &index) {
            switch wireType {
            case 0:
                _ = readVarint(bytes: bytes, index: &index)
            case 1:
                guard index + 8 <= bytes.count else { return values }
                index += 8
            case 2:
                guard let length = readVarint(bytes: bytes, index: &index) else { return values }
                let end = index + Int(length)
                guard end <= bytes.count else { return values }
                if number == fieldNumber {
                    values.append(Array(bytes[index..<end]))
                }
                index = end
            case 5:
                guard index + 4 <= bytes.count else { return values }
                index += 4
            default:
                return values
            }
        }
        return values
    }

    private static func normalized(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty
        else {
            return nil
        }
        return value
    }

    private static func readTag(bytes: [UInt8], index: inout Int) -> (UInt64, UInt64)? {
        guard let key = readVarint(bytes: bytes, index: &index), key != 0 else { return nil }
        return (key >> 3, key & 0x07)
    }

    private static func readVarint(bytes: [UInt8], index: inout Int) -> UInt64? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while index < bytes.count, shift < 64 {
            let byte = bytes[index]
            index += 1
            value |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return value }
            shift += 7
        }
        return nil
    }
}
