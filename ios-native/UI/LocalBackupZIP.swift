import Foundation
import CryptoKit
import zlib

// ZIP data is read into private staging by streaming, without trusting embedded
// permissions, links, or extraction paths. Legacy exports use raw DEFLATE.
enum BackupZIP {
    static let maxCount = 50_000
    static let maxBytes: UInt64 = 24 * 1024 * 1024 * 1024
    private static let bufferSize = 256 * 1024

    struct Integrity: Codable, Equatable {
        let bytes: UInt64
        let sha256: String
    }

    struct Entry {
        let name: String
        let isDirectory: Bool
        let flags: UInt16
        let method: UInt16
        let crc: UInt32
        let compressedSize: UInt64
        let size: UInt64
        let header: UInt64
        var dataOffset: UInt64 = 0
    }

    enum Failure: LocalizedError {
        case corrupt, unsupported, tooLarge, unsafe
        var errorDescription: String? {
            switch self {
            case .corrupt: return "ZIP 损坏或文件校验失败。"
            case .unsupported: return "无法读取这种 ZIP 格式。请选择自媒体助手导出的备份。"
            case .tooLarge: return "备份超过 24 GB 或包含超过 5 万项。"
            case .unsafe: return "ZIP 包含不受支持的路径或文件类型，已停止导入。"
            }
        }
    }

    final class Reader {
        private let file: FileHandle
        let entries: [Entry]

        init(url: URL) throws {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw Failure.unsafe }
            file = try FileHandle(forReadingFrom: url)
            do { entries = try Self.readEntries(file) }
            catch { try? file.close(); throw error }
        }

        deinit { try? file.close() }

        private static func readEntries(_ file: FileHandle) throws -> [Entry] {
            let length = try file.seekToEnd()
            guard length < maxBytes + 256 * 1024 * 1024 else { throw Failure.tooLarge }
            guard length >= 22 else { throw Failure.corrupt }
            let tailLength = Int(min(65_557, length))
            try file.seek(toOffset: length - UInt64(tailLength))
            let tail = try readExactly(file, tailLength)
            guard let end = (0...(tail.count - 22)).reversed().first(where: {
                tail.u32($0) == 0x06054b50 && $0 + 22 + Int(tail.u16($0 + 20)) == tail.count
            }) else { throw Failure.corrupt }
            let diskNumber = tail.u16(end + 4)
            let diskStart = tail.u16(end + 6)
            let diskCount = tail.u16(end + 8)
            let eocdCount = tail.u16(end + 10)
            guard (diskNumber == 0 || diskNumber == UInt16.max),
                  (diskStart == 0 || diskStart == UInt16.max),
                  diskCount == eocdCount else { throw Failure.unsupported }

            var centralEnd = length - UInt64(tail.count - end)
            var count = UInt64(eocdCount)
            var centralSize = UInt64(tail.u32(end + 12))
            var centralOffset = UInt64(tail.u32(end + 16))
            let needsZIP64 = diskNumber == UInt16.max || diskStart == UInt16.max
                || count == UInt16.max || centralSize == UInt32.max || centralOffset == UInt32.max

            var foundZIP64 = false
            if centralEnd >= 76 {
                try file.seek(toOffset: centralEnd - 20)
                let locator = try readExactly(file, 20)
                if locator.u32(0) == 0x07064b50 {
                    let zip64Offset = locator.u64(8)
                    if needsZIP64 {
                        guard locator.u32(4) == 0, locator.u32(16) == 1,
                              zip64Offset <= centralEnd - 76 else { throw Failure.unsupported }
                        try file.seek(toOffset: zip64Offset)
                        let zip64 = try readExactly(file, 56)
                        guard zip64.u32(0) == 0x06064b50, zip64.u64(4) >= 44,
                              zip64.u64(4) == centralEnd - zip64Offset - 32,
                              zip64.u32(16) == 0, zip64.u32(20) == 0,
                              zip64.u64(24) == zip64.u64(32) else { throw Failure.unsupported }
                        count = zip64.u64(32)
                        centralSize = zip64.u64(40)
                        centralOffset = zip64.u64(48)
                        centralEnd = zip64Offset
                        foundZIP64 = true
                    } else if locator.u32(4) == 0, locator.u32(16) == 1,
                              zip64Offset <= centralEnd - 76 {
                        try file.seek(toOffset: zip64Offset)
                        let zip64 = try readExactly(file, 56)
                        if zip64.u32(0) == 0x06064b50, zip64.u64(4) >= 44,
                           zip64.u64(4) == centralEnd - zip64Offset - 32 {
                            guard zip64.u32(16) == 0, zip64.u32(20) == 0,
                                  zip64.u64(24) == zip64.u64(32) else { throw Failure.unsupported }
                            count = zip64.u64(32)
                            centralSize = zip64.u64(40)
                            centralOffset = zip64.u64(48)
                            centralEnd = zip64Offset
                            foundZIP64 = true
                        }
                    }
                }
            }
            if needsZIP64 && !foundZIP64 {
                throw centralEnd < 76 ? Failure.corrupt : Failure.unsupported
            }

            guard count > 0 else { throw Failure.corrupt }
            guard count <= maxCount else { throw Failure.tooLarge }
            guard centralOffset <= centralEnd, centralSize == centralEnd - centralOffset else { throw Failure.corrupt }
            try file.seek(toOffset: centralOffset)
            var items = [Entry]()
            var recordedNames = Set<String>()
            var total: UInt64 = 0
            for _ in 0..<count {
                try Task.checkCancellation()
                let header = try readExactly(file, 46)
                guard header.u32(0) == 0x02014b50 else { throw Failure.corrupt }
                let cdDiskStart = header.u16(34)
                guard cdDiskStart == 0 || cdDiskStart == UInt16.max else { throw Failure.unsupported }
                let nameLength = Int(header.u16(28))
                let extraLength = Int(header.u16(30))
                let commentLength = Int(header.u16(32))
                guard nameLength > 0, nameLength <= 1024, try file.offset() <= centralEnd,
                      UInt64(nameLength + extraLength + commentLength) <= centralEnd - (try file.offset()) else { throw Failure.unsafe }
                let nameBytes = try readExactly(file, nameLength)
                let extra = try readExactly(file, extraLength)
                try file.seek(toOffset: file.offset() + UInt64(commentLength))
                guard let name = String(data: nameBytes, encoding: .utf8),
                      isSafePath(name, directory: name.hasSuffix("/")),
                      recordedNames.insert(normalized(name)).inserted else { throw Failure.unsafe }
                let flags = header.u16(8), method = header.u16(10)
                guard flags & ~UInt16(0x080e) == 0, method == 0 || method == 8 else { throw Failure.unsupported }
                let mode = (header.u32(38) >> 16) & 0xf000
                let directory = name.hasSuffix("/")
                guard (mode == 0 || mode == (directory ? 0x4000 : 0x8000)),
                      directory || (header.u32(38) & 0x10 == 0) else { throw Failure.unsafe }
                let fields = try zip64Fields(extra: extra, size: header.u32(24), compressed: header.u32(20), offset: header.u32(42), diskStart: cdDiskStart)
                guard fields.size <= maxBytes - total else { throw Failure.tooLarge }
                guard fields.compressed <= centralOffset, fields.offset < centralOffset,
                      !directory || fields.size == 0,
                      method != 0 || fields.size == fields.compressed else { throw Failure.corrupt }
                total += fields.size
                items.append(Entry(name: name, isDirectory: directory, flags: flags, method: method, crc: header.u32(16),
                                   compressedSize: fields.compressed, size: fields.size, header: fields.offset))
            }
            guard try file.offset() == centralEnd else { throw Failure.corrupt }

            let ordered = items.sorted { $0.header < $1.header }
            var previousEnd: UInt64 = 0
            return try ordered.map { item in
                try Task.checkCancellation()
                var entry = item
                guard item.header >= previousEnd, centralOffset - item.header >= 30 else { throw Failure.corrupt }
                try file.seek(toOffset: item.header)
                let local = try readExactly(file, 30)
                let nameLength = Int(local.u16(26))
                let extraLength = UInt64(local.u16(28))
                guard local.u32(0) == 0x04034b50, local.u16(6) == item.flags,
                      local.u16(8) == item.method, nameLength == item.name.utf8.count,
                      try readExactly(file, nameLength) == Data(item.name.utf8) else { throw Failure.corrupt }
                entry.dataOffset = item.header + 30 + UInt64(nameLength) + extraLength
                guard entry.dataOffset <= centralOffset,
                      entry.compressedSize <= centralOffset - entry.dataOffset else { throw Failure.corrupt }
                if item.flags & 0x0008 == 0 {
                    let localExtra = try readExactly(file, Int(extraLength))
                    let fields = try localZip64Fields(extra: localExtra, size: local.u32(22), compressed: local.u32(18))
                    guard local.u32(14) == item.crc, fields.size == item.size, fields.compressed == item.compressedSize
                    else { throw Failure.corrupt }
                }
                previousEnd = entry.dataOffset + entry.compressedSize
                return entry
            }
        }

        private static func zip64Fields(extra: Data, size: UInt32, compressed: UInt32, offset: UInt32, diskStart: UInt16)
        throws -> (size: UInt64, compressed: UInt64, offset: UInt64) {
            guard size == .max || compressed == .max || offset == .max || diskStart == .max else {
                return (UInt64(size), UInt64(compressed), UInt64(offset))
            }
            var position = 0
            while position + 4 <= extra.count {
                let field = extra.u16(position)
                let end = position + 4 + Int(extra.u16(position + 2))
                position += 4
                guard end <= extra.count else { throw Failure.corrupt }
                if field == 1 {
                    func value(_ raw: UInt32) throws -> UInt64 {
                        guard raw == .max else { return UInt64(raw) }
                        guard position + 8 <= end else { throw Failure.corrupt }
                        defer { position += 8 }
                        return extra.u64(position)
                    }
                    let result = try (value(size), value(compressed), value(offset))
                    if diskStart == .max {
                        guard position + 4 <= end, extra.u32(position) == 0 else { throw Failure.unsupported }
                    }
                    return result
                }
                position = end
            }
            throw Failure.corrupt
        }

        private static func localZip64Fields(extra: Data, size: UInt32, compressed: UInt32)
        throws -> (size: UInt64, compressed: UInt64) {
            var position = 0
            while position + 4 <= extra.count {
                let field = extra.u16(position)
                let end = position + 4 + Int(extra.u16(position + 2))
                position += 4
                guard end <= extra.count else { throw Failure.corrupt }
                if field == 1 {
                    let length = end - position
                    if length >= 16 {
                        // PKWARE APPNOTE 4.5.3 requires both Original Size and Compressed Size
                        // in fixed order inside Local File Header ZIP64 extra field (0x0001).
                        let originalSize = extra.u64(position)
                        let compressedSize = extra.u64(position + 8)
                        if size != .max && originalSize != UInt64(size) { throw Failure.corrupt }
                        if compressed != .max && compressedSize != UInt64(compressed) { throw Failure.corrupt }
                        return (originalSize, compressedSize)
                    }
                    if length == 8, (size == .max) != (compressed == .max) {
                        let value = extra.u64(position)
                        return size == .max ? (value, UInt64(compressed)) : (UInt64(size), value)
                    }
                    if length == 0, size != .max, compressed != .max {
                        return (UInt64(size), UInt64(compressed))
                    }
                    throw Failure.corrupt
                }
                position = end
            }
            guard size != .max, compressed != .max else { throw Failure.corrupt }
            return (UInt64(size), UInt64(compressed))
        }

        // A nil destination checks bytes without writing (folder and legacy metadata entries).
        func extract(_ entry: Entry, to destination: URL?) throws -> Integrity {
            var output: FileHandle?
            var createdDestination = false
            if let destination {
                let manager = FileManager.default
                try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard manager.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600])
                else { throw CocoaError(.fileWriteUnknown) }
                createdDestination = true
                output = try FileHandle(forWritingTo: destination)
            }
            defer {
                try? output?.close()
                if createdDestination, output != nil, let destination {
                    try? FileManager.default.removeItem(at: destination)
                }
            }

            var digester = SHA256()
            var crc: uLong = 0
            var bytes: UInt64 = 0
            func consume(_ data: Data) throws {
                guard UInt64(data.count) <= entry.size - bytes else { throw Failure.corrupt }
                bytes += UInt64(data.count)
                crc = data.withUnsafeBytes { crc32(crc, $0.bindMemory(to: UInt8.self).baseAddress, uInt(data.count)) }
                digester.update(data: data)
                try output?.write(contentsOf: data)
            }

            try file.seek(toOffset: entry.dataOffset)
            var remaining = entry.compressedSize
            if entry.method == 0 {
                while remaining > 0 {
                    try Task.checkCancellation()
                    let data = try readExactly(file, Int(min(remaining, UInt64(bufferSize))))
                    try consume(data)
                    remaining -= UInt64(data.count)
                }
            } else {
                var stream = z_stream()
                guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
                else { throw Failure.unsupported }
                defer { inflateEnd(&stream) }
                var finished = false
                var buffer = Data(count: bufferSize)
                while !finished {
                    try Task.checkCancellation()
                    var input = try readExactly(file, Int(min(remaining, UInt64(bufferSize))))
                    remaining -= UInt64(input.count)
                    let inputCount = input.count
                    try input.withUnsafeMutableBytes { chunk in
                        stream.next_in = chunk.bindMemory(to: UInt8.self).baseAddress
                        stream.avail_in = uInt(inputCount)
                        repeat {
                            try Task.checkCancellation()
                            let before = stream.avail_in
                            let status = buffer.withUnsafeMutableBytes { output in
                                stream.next_out = output.bindMemory(to: UInt8.self).baseAddress
                                stream.avail_out = uInt(bufferSize)
                                return inflate(&stream, Z_NO_FLUSH)
                            }
                            let written = bufferSize - Int(stream.avail_out)
                            if written > 0 { try consume(buffer.prefix(written)) }
                            if status == Z_STREAM_END {
                                guard stream.avail_in == 0, remaining == 0 else { throw Failure.corrupt }
                                finished = true
                                break
                            }
                            if status == Z_BUF_ERROR, stream.avail_in == 0, remaining > 0 { break }
                            guard status == Z_OK, written > 0 || stream.avail_in < before else { throw Failure.corrupt }
                        } while stream.avail_in > 0 || stream.avail_out == 0
                    }
                    guard finished || remaining > 0 else { throw Failure.corrupt }
                }
            }
            guard bytes == entry.size, crc == entry.crc else { throw Failure.corrupt }
            try output?.close()
            output = nil
            return Integrity(bytes: bytes, sha256: Self.hex(digester.finalize()))
        }

        private static func hex(_ digest: SHA256.Digest) -> String {
            digest.map { String(format: "%02x", $0) }.joined()
        }
    }

    static func copyAndHash(_ source: URL, to destination: URL? = nil) throws -> Integrity {
        var output: FileHandle?
        var createdDestination = false
        if let destination {
            let manager = FileManager.default
            try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard manager.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600])
            else { throw CocoaError(.fileWriteUnknown) }
            createdDestination = true
            output = try FileHandle(forWritingTo: destination)
        }
        defer {
            try? output?.close()
            if createdDestination, output != nil, let destination {
                try? FileManager.default.removeItem(at: destination)
            }
        }

        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        var hash = SHA256()
        var bytes: UInt64 = 0
        while let data = try input.read(upToCount: bufferSize), !data.isEmpty {
            try Task.checkCancellation()
            bytes += UInt64(data.count)
            guard bytes <= maxBytes else { throw Failure.tooLarge }
            hash.update(data: data)
            try output?.write(contentsOf: data)
        }
        try output?.close()
        output = nil
        return Integrity(bytes: bytes, sha256: hash.finalize().map { String(format: "%02x", $0) }.joined())
    }

    static func isSafePath(_ name: String, directory: Bool = false) -> Bool {
        let path = directory ? String(name.dropLast()) : name
        guard !path.contains("\\"), !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        return components.count <= 6 && components.allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255
        }
    }

    static func normalized(_ path: String) -> String {
        (path.hasSuffix("/") ? String(path.dropLast()) : path)
            .precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func readExactly(_ handle: FileHandle, _ count: Int) throws -> Data {
        if count == 0 { return Data() }
        guard let bytes = try handle.read(upToCount: count), bytes.count == count else { throw Failure.corrupt }
        return bytes
    }
}

private extension Data {
    func u16(_ position: Int) -> UInt16 {
        UInt16(self[position]) | UInt16(self[position + 1]) << 8
    }

    func u32(_ position: Int) -> UInt32 {
        UInt32(u16(position)) | UInt32(u16(position + 2)) << 16
    }

    func u64(_ position: Int) -> UInt64 {
        UInt64(u32(position)) | UInt64(u32(position + 4)) << 32
    }
}
