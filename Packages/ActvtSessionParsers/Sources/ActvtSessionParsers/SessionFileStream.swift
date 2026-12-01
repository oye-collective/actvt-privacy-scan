//
//  SessionFileStream.swift
//  ActvtSessionParsers
//

import Foundation
import CZstd

/// What a session's transcript is made of, front to back: one file for most
/// sessions, several for a Codex thread that was reverted or forked. Codex
/// then starts a new rollout file that inherits the front of an older one, up
/// to a byte offset on a record boundary, and writes only what comes after
/// (T-076, oye-collective/actvt-macos#91). Every reader takes the slices as
/// one run of bytes, so an offset means the same thing to all of them.
public struct SessionContent: Sendable, Hashable {

    public struct Slice: Sendable, Hashable {
        public let url: URL
        /// How many content bytes are taken from the front of the file, or
        /// nil for all of it.
        public let length: UInt64?

        public init(url: URL, length: UInt64? = nil) {
            self.url = url
            self.length = length
        }

        /// The content bytes this slice holds now.
        public func size() throws -> UInt64 {
            let whole = try SessionFileStream.contentSize(of: url)
            return length.map { min($0, whole) } ?? whole
        }
    }

    public let slices: [Slice]

    public init(slices: [Slice]) {
        self.slices = slices
    }

    /// No bytes.
    public static let empty = SessionContent(slices: [])

    /// The whole of one file.
    public init(_ url: URL) {
        self.init(slices: [Slice(url: url)])
    }

    public func size() throws -> UInt64 {
        try slices.reduce(0) { try $0 + $1.size() }
    }
}

/// A session's content, read front to back in chunks.
///
/// Most transcripts are plain `.jsonl`. The Codex desktop app compresses
/// rollouts older than about a week into `.jsonl.zst` (T-024,
/// oye-collective/actvt-macos#53), so a `.zst` file is decoded as it is read,
/// with bounded buffers. Every byte count and offset here is in content
/// (decoded) bytes, counted across the session's slices, which is what the
/// line reader and transcript windows mean by a position. Decode only.
public final class SessionFileStream {

    public enum Failure: Error, CustomStringConvertible {
        case decoder(String)
        public var description: String {
            switch self {
            case .decoder(let message): "zstd: \(message)"
            }
        }
    }

    /// Whether `url` names a compressed transcript.
    public static func isCompressed(_ url: URL) -> Bool {
        url.pathExtension == "zst"
    }

    private var pending: ArraySlice<SessionContent.Slice>
    /// The slice being read, its file, and how many of its bytes are left to
    /// hand out. Nil once every slice is read.
    private var current: (slice: SessionContent.Slice, file: FileReader, left: UInt64)?

    public convenience init(url: URL) throws {
        try self.init(content: SessionContent(url))
    }

    public init(content: SessionContent) throws {
        pending = content.slices[...]
        try openNext()
    }

    private func openNext() throws {
        current = nil
        guard let slice = pending.popFirst() else { return }
        current = (slice, try FileReader(url: slice.url), slice.length ?? .max)
    }

    /// Up to `count` content bytes, or nil at the end.
    public func read(upToCount count: Int) throws -> Data? {
        while let reading = current {
            let want = Int(min(UInt64(count), reading.left))
            if want > 0, let chunk = try reading.file.read(upToCount: want) {
                current?.left -= UInt64(chunk.count)
                return chunk
            }
            try openNext()
        }
        return nil
    }

    /// Move to content offset `offset`, from the start of a stream not yet
    /// read. A compressed file is decoded up to it.
    public func seek(toOffset offset: UInt64) throws {
        var remaining = offset
        while remaining > 0, let reading = current {
            // Whole slices before the offset are passed over unopened. The
            // last one is sought in directly, which stops at its end.
            if !pending.isEmpty {
                let size = try reading.slice.size()
                if remaining >= size {
                    remaining -= size
                    try openNext()
                    continue
                }
            }
            try reading.file.seek(toOffset: remaining)
            current?.left = reading.left > remaining ? reading.left - remaining : 0
            remaining = 0
        }
    }

    /// The number of content bytes in the file at `url`: its size on disk,
    /// or, compressed, the size it decodes to.
    public static func contentSize(of url: URL) throws -> UInt64 {
        guard isCompressed(url) else {
            let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
            return size?.uint64Value ?? 0
        }
        let stream = try SessionFileStream(url: url)
        var total: UInt64 = 0
        while let chunk = try stream.read(upToCount: 1024 * 1024) { total += UInt64(chunk.count) }
        return total
    }
}

/// One file's content, plain or decoded.
private final class FileReader {

    private let handle: FileHandle
    private let dstream: OpaquePointer?
    private var input: [UInt8] = []
    private var inputPosition = 0
    private var inputEnded = false

    init(url: URL) throws {
        handle = try FileHandle(forReadingFrom: url)
        guard SessionFileStream.isCompressed(url) else {
            dstream = nil
            return
        }
        guard let stream = ZSTD_createDStream() else {
            try? handle.close()
            throw SessionFileStream.Failure.decoder("could not create a decoder")
        }
        ZSTD_initDStream(stream)
        dstream = stream
    }

    deinit {
        if let dstream { ZSTD_freeDStream(dstream) }
        try? handle.close()
    }

    /// Up to `count` content bytes, or nil at the end.
    func read(upToCount count: Int) throws -> Data? {
        guard let dstream else {
            let chunk = try handle.read(upToCount: count)
            return chunk?.isEmpty == false ? chunk : nil
        }
        var output = Data(count: count)
        while true {
            var produced = 0
            let position = inputPosition
            var consumed = position
            let result = input.withUnsafeBytes { source in
                output.withUnsafeMutableBytes { destination in
                    var inBuffer = ZSTD_inBuffer(src: source.baseAddress, size: source.count, pos: position)
                    var outBuffer = ZSTD_outBuffer(dst: destination.baseAddress, size: count, pos: 0)
                    let result = ZSTD_decompressStream(dstream, &outBuffer, &inBuffer)
                    consumed = inBuffer.pos
                    produced = outBuffer.pos
                    return result
                }
            }
            inputPosition = consumed
            if ZSTD_isError(result) != 0 {
                throw SessionFileStream.Failure.decoder(String(cString: ZSTD_getErrorName(result)))
            }
            if produced > 0 { return output.prefix(produced) }
            if inputPosition < input.count { continue }
            // The decoder holds nothing more for this input: read the next
            // compressed chunk, or stop at the end of the file. A file cut
            // short ends where its data does.
            if inputEnded { return nil }
            let chunk = try handle.read(upToCount: ZSTD_DStreamInSize()) ?? Data()
            if chunk.isEmpty {
                inputEnded = true
            } else {
                input = [UInt8](chunk)
                inputPosition = 0
            }
        }
    }

    /// Move to content offset `offset`, from the start of a stream not yet
    /// read. A compressed file is decoded up to it.
    func seek(toOffset offset: UInt64) throws {
        guard dstream != nil else {
            try handle.seek(toOffset: offset)
            return
        }
        var remaining = offset
        while remaining > 0 {
            guard let chunk = try read(upToCount: Int(min(remaining, 256 * 1024))) else { return }
            remaining -= UInt64(chunk.count)
        }
    }
}
