import Foundation
import zlib

/// Why a package was not unpacked. The Android names are the same.
enum ExtractionResult: String, Equatable {
  case ok = "OK"
  case destinationExists = "DESTINATION_EXISTS"
  case tooLarge = "TOO_LARGE"
  case diskFull = "DISK_FULL"
  case ioFailure = "IO_FAILURE"
  /// The archive is damaged, or holds bytes its directory does not account for.
  case corrupt = "CORRUPT"
  /// A local header disagrees with the central directory.
  case headerMismatch = "HEADER_MISMATCH"
  case encrypted = "ENCRYPTED"
  case zip64 = "ZIP64"
  /// A compression method or zip feature outside the supported set.
  case unsupported = "UNSUPPORTED"
  /// A symlink, directory or other special entry.
  case notRegular = "NOT_REGULAR"
  case unsafePath = "UNSAFE_PATH"
  case extraEntry = "EXTRA_ENTRY"
  case missingEntry = "MISSING_ENTRY"
  case duplicateEntry = "DUPLICATE_ENTRY"
  case sizeMismatch = "SIZE_MISMATCH"
}

struct ExtractionConfig {
  /// Limit on the unpacked size of the whole package.
  var maxTotalSize: Int64 = 512 * 1024 * 1024
  /// Space left free after unpacking.
  var freeSpaceReserve: Int64 = 50 * 1024 * 1024
  /// Nil when the platform cannot say, which does not block unpacking.
  var freeSpace: (URL) -> Int64? = ExtractionConfig.usableBytes(at:)

  /// Counts space the system would purge to make room, where the volume reports it.
  static func usableBytes(at directory: URL) -> Int64? {
    var existing = directory.standardizedFileURL
    while !FileManager.default.fileExists(atPath: existing.path), existing.pathComponents.count > 1 {
      existing.deleteLastPathComponent()
    }
    let values = try? existing.resourceValues(forKeys: [
      .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
    ])
    if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
      return important
    }
    return values?.volumeAvailableCapacity.map(Int64.init)
  }
}

/// Unpacks a package into a new directory: exactly the files the signed manifest lists, or nothing.
///
/// A strict reader of the zip format (stored and deflate only). The system zlib inflates, as on
/// Android, because it reports exactly how much input it used. `ArchiveExtractor.kt` applies the
/// same checks in the same order.
enum ArchiveExtractor {
  static func extract(
    archive: URL,
    manifest: ParsedManifest,
    destination: URL,
    config: ExtractionConfig = ExtractionConfig()
  ) -> ExtractionResult {
    let fm = FileManager.default
    if fm.fileExists(atPath: destination.path) { return .destinationExists }

    // Keyed by the bytes of the name: `String` equality would merge different spellings.
    var expected = [Array(OtaPaths.bundleFileName.utf8): manifest.bundleSizeBytes]
    for asset in manifest.assets { expected[Array(asset.relativePath.utf8)] = asset.sizeBytes }
    // The manifest parser has already bounded the sum.
    let total = expected.values.reduce(0, +)
    if total > config.maxTotalSize { return .tooLarge }
    if let free = config.freeSpace(destination), free - config.freeSpaceReserve < total { return .diskFull }

    guard let input = SafeFiles.openRegularFile(archive) else { return .ioFailure }
    defer { try? input.close() }

    var created = false
    var succeeded = false
    // A partial result must never look complete.
    defer { if created && !succeeded { try? fm.removeItem(at: destination) } }
    do {
      // The whole archive is checked before anything is written.
      let entries = try Reader(input: input, expected: expected).entries()

      try fm.createDirectory(
        at: destination.deletingLastPathComponent(),
        withIntermediateDirectories: true
      )
      try fm.createDirectory(at: destination, withIntermediateDirectories: false)
      created = true
      for entry in entries {
        try write(input, entry, to: destination.appendingPathComponent(entry.path))
      }
      succeeded = true
      return .ok
    } catch let rejected as Rejected {
      return rejected.result
    } catch {
      return isNoSpace(error) ? .diskFull : .ioFailure
    }
  }

  private struct Rejected: Error {
    let result: ExtractionResult

    init(_ result: ExtractionResult) { self.result = result }
  }

  private struct Entry {
    let path: String
    let name: [UInt8]
    let flags: Int
    let method: Int
    let crc: Int64
    let compressedSize: Int64
    let size: Int64
    let headerOffset: Int64
    var dataOffset: Int64 = 0
  }

  /// Little-endian fields of a header.
  private struct Header {
    let bytes: [UInt8]

    func u16(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }

    func u32(_ at: Int) -> Int64 { Int64(u16(at)) | Int64(u16(at + 2)) << 16 }

    func slice(_ from: Int, _ length: Int) -> [UInt8] { Array(bytes[from..<(from + length)]) }
  }

  private static let endSize: Int64 = 22
  private static let centralSize = 46
  private static let localSize: Int64 = 30
  private static let zip64LocatorSize: Int64 = 20
  private static let maxDirectorySize: Int64 = 16 * 1024 * 1024
  private static let bufferSize = 64 * 1024

  private struct Reader {
    let input: FileHandle
    let expected: [[UInt8]: Int64]

    func entries() throws -> [Entry] {
      let length = Int64(try input.seekToEnd())
      if length < ArchiveExtractor.endSize { throw Rejected(.corrupt) }
      let endOffset = length - ArchiveExtractor.endSize
      let end = Header(bytes: try read(endOffset, Int(ArchiveExtractor.endSize)))
      if end.u32(0) != 0x0605_4B50 { throw Rejected(.corrupt) }

      let count = end.u16(10)
      let directorySize = end.u32(12)
      let directoryOffset = end.u32(16)
      var hasLocator = false
      if endOffset >= ArchiveExtractor.zip64LocatorSize {
        let locator = Header(bytes: try read(endOffset - ArchiveExtractor.zip64LocatorSize, 4))
        hasLocator = locator.u32(0) == 0x0706_4B50
      }
      if hasLocator || count == 0xFFFF || end.u16(8) == 0xFFFF
        || directorySize == 0xFFFF_FFFF || directoryOffset == 0xFFFF_FFFF {
        throw Rejected(.zip64)
      }
      if end.u16(4) != 0 || end.u16(6) != 0 || end.u16(8) != count { throw Rejected(.unsupported) }
      if end.u16(20) != 0 || directoryOffset + directorySize != endOffset { throw Rejected(.corrupt) }
      if directorySize > ArchiveExtractor.maxDirectorySize { throw Rejected(.tooLarge) }

      var entries = try directory(try read(directoryOffset, Int(directorySize)), count: count)
      try locateData(&entries, directoryOffset: directoryOffset)
      return entries
    }

    private func directory(_ bytes: [UInt8], count: Int) throws -> [Entry] {
      let header = Header(bytes: bytes)
      var entries: [Entry] = []
      var seen: Set<[UInt8]> = []
      var at = 0
      for _ in 0..<count {
        if bytes.count - at < ArchiveExtractor.centralSize || header.u32(at) != 0x0201_4B50 {
          throw Rejected(.corrupt)
        }
        let flags = header.u16(at + 8)
        let method = header.u16(at + 10)
        let compressedSize = header.u32(at + 20)
        let size = header.u32(at + 24)
        let nameLength = header.u16(at + 28)
        let extraLength = header.u16(at + 30)
        let commentLength = header.u16(at + 32)
        let disk = header.u16(at + 34)
        let attributes = header.u32(at + 38)
        let offset = header.u32(at + 42)
        let recordLength = ArchiveExtractor.centralSize + nameLength + extraLength + commentLength
        if bytes.count - at < recordLength { throw Rejected(.corrupt) }
        let name = header.slice(at + ArchiveExtractor.centralSize, nameLength)
        let extra = header.slice(at + ArchiveExtractor.centralSize + nameLength, extraLength)

        if flags & 0x2041 != 0 || method == 99 { throw Rejected(.encrypted) }
        let hasZip64Field = try hasZip64Field(extra)
        if compressedSize == 0xFFFF_FFFF || size == 0xFFFF_FFFF || offset == 0xFFFF_FFFF
          || disk == 0xFFFF || hasZip64Field {
          throw Rejected(.zip64)
        }
        if flags & 0x8 != 0 { throw Rejected(.unsupported) }
        if method != 0 && method != 8 { throw Rejected(.unsupported) }
        if disk != 0 || commentLength != 0 { throw Rejected(.unsupported) }
        // Unix file type in the high half, DOS directory bit in the low byte.
        let type = Int(attributes >> 16) & 0xF000
        if (type != 0 && type != 0x8000) || attributes & 0x10 != 0 { throw Rejected(.notRegular) }
        if name.last == UInt8(ascii: "/") { throw Rejected(.notRegular) }

        // Decoding replaces malformed sequences, so a lossless round trip proves valid UTF-8.
        let path = String(decoding: name, as: UTF8.self)
        if !path.utf8.elementsEqual(name) || !PathGuard.isSafeRelativePath(path) {
          throw Rejected(.unsafePath)
        }
        guard let expectedSize = expected[name] else { throw Rejected(.extraEntry) }
        if !seen.insert(name).inserted { throw Rejected(.duplicateEntry) }
        if size != expectedSize || (method == 0 && compressedSize != size) { throw Rejected(.sizeMismatch) }

        entries.append(Entry(
          path: path,
          name: name,
          flags: flags,
          method: method,
          crc: header.u32(at + 16),
          compressedSize: compressedSize,
          size: size,
          headerOffset: offset
        ))
        at += recordLength
      }
      if at != bytes.count { throw Rejected(.corrupt) }
      if seen.count != expected.count { throw Rejected(.missingEntry) }
      return entries
    }

    /// Checks each local header, and that the entries fill the archive up to the directory with no
    /// gap or overlap, so there is nothing that another reader could see and this one does not.
    private func locateData(_ entries: inout [Entry], directoryOffset: Int64) throws {
      var position: Int64 = 0
      // Ties keep directory order, as the stable sort on Android does.
      let order = entries.indices.sorted {
        (entries[$0].headerOffset, $0) < (entries[$1].headerOffset, $1)
      }
      for index in order {
        let entry = entries[index]
        if entry.headerOffset != position || directoryOffset - position < ArchiveExtractor.localSize {
          throw Rejected(.corrupt)
        }
        let header = Header(bytes: try read(position, Int(ArchiveExtractor.localSize)))
        if header.u32(0) != 0x0403_4B50 { throw Rejected(.corrupt) }
        let nameLength = header.u16(26)
        let extraLength = header.u16(28)
        if header.u16(6) != entry.flags || header.u16(8) != entry.method || header.u32(14) != entry.crc
          || header.u32(18) != entry.compressedSize || header.u32(22) != entry.size
          || nameLength != entry.name.count {
          throw Rejected(.headerMismatch)
        }
        let nameOffset = position + ArchiveExtractor.localSize
        let dataOffset = nameOffset + Int64(nameLength + extraLength)
        if dataOffset > directoryOffset { throw Rejected(.corrupt) }
        if try read(nameOffset, nameLength) != entry.name { throw Rejected(.headerMismatch) }
        if try hasZip64Field(try read(nameOffset + Int64(nameLength), extraLength)) {
          throw Rejected(.zip64)
        }
        entries[index].dataOffset = dataOffset
        position = dataOffset + entry.compressedSize
        if position > directoryOffset { throw Rejected(.corrupt) }
      }
      if position != directoryOffset { throw Rejected(.corrupt) }
    }

    private func read(_ offset: Int64, _ count: Int) throws -> [UInt8] {
      if count == 0 { return [] }
      try input.seek(toOffset: UInt64(offset))
      guard let data = try input.read(upToCount: count), data.count == count else {
        throw Rejected(.corrupt)
      }
      return [UInt8](data)
    }

    private func hasZip64Field(_ extra: [UInt8]) throws -> Bool {
      let header = Header(bytes: extra)
      var at = 0
      var found = false
      while extra.count - at >= 4 {
        let size = header.u16(at + 2)
        if extra.count - at - 4 < size { throw Rejected(.corrupt) }
        if header.u16(at) == 0x0001 { found = true }
        at += 4 + size
      }
      return found
    }
  }

  /// Streams one entry to a new file, never writing more than its signed size.
  private static func write(_ input: FileHandle, _ entry: Entry, to target: URL) throws {
    try FileManager.default.createDirectory(
      at: target.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    let descriptor: Int32 = target.withUnsafeFileSystemRepresentation { path in
      guard let path else { return -1 }
      return open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
    }
    guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? output.close() }

    var crc = crc32(0, nil, 0)
    var written: Int64 = 0
    let sink: ([UInt8], Int) throws -> Void = { bytes, count in
      if Int64(count) > entry.size - written { throw Rejected(.sizeMismatch) }
      if count == 0 { return }
      try output.write(contentsOf: bytes[0..<count])
      crc = bytes.withUnsafeBufferPointer { crc32(crc, $0.baseAddress, uInt(count)) }
      written += Int64(count)
    }
    try input.seek(toOffset: UInt64(entry.dataOffset))
    if entry.method == 0 {
      try copy(input, entry.compressedSize, sink)
    } else {
      try inflateEntry(input, entry.compressedSize, sink)
    }
    try output.synchronize()
    if written != entry.size { throw Rejected(.sizeMismatch) }
    if Int64(crc) != entry.crc { throw Rejected(.corrupt) }
  }

  private static func readChunk(_ input: FileHandle, _ left: Int64) throws -> [UInt8] {
    let count = Int(min(left, Int64(bufferSize)))
    guard let data = try input.read(upToCount: count), data.count == count else {
      throw Rejected(.corrupt)
    }
    return [UInt8](data)
  }

  private static func copy(
    _ input: FileHandle,
    _ size: Int64,
    _ sink: ([UInt8], Int) throws -> Void
  ) throws {
    var left = size
    while left > 0 {
      let chunk = try readChunk(input, left)
      try sink(chunk, chunk.count)
      left -= Int64(chunk.count)
    }
  }

  private static func inflateEntry(
    _ input: FileHandle,
    _ compressedSize: Int64,
    _ sink: ([UInt8], Int) throws -> Void
  ) throws {
    var stream = z_stream()
    // Negative window bits: raw deflate, without a zlib header.
    guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
    else { throw Rejected(.ioFailure) }
    defer { inflateEnd(&stream) }

    // Allocated rather than arrays: zlib keeps the input pointer between calls.
    let compressed = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
    defer { compressed.deallocate() }
    var output = [UInt8](repeating: 0, count: bufferSize)
    var left = compressedSize
    var status = Z_OK
    while status != Z_STREAM_END {
      if stream.avail_in == 0 && left > 0 {
        let chunk = try readChunk(input, left)
        compressed.initialize(from: chunk, count: chunk.count)
        stream.next_in = compressed
        stream.avail_in = uInt(chunk.count)
        left -= Int64(chunk.count)
      }
      let produced = output.withUnsafeMutableBufferPointer { buffer -> Int in
        stream.next_out = buffer.baseAddress
        stream.avail_out = uInt(buffer.count)
        status = inflate(&stream, Z_NO_FLUSH)
        return buffer.count - Int(stream.avail_out)
      }
      // `Z_BUF_ERROR` here means truncated input: no progress was possible.
      if status != Z_OK && status != Z_STREAM_END { throw Rejected(.corrupt) }
      try sink(output, produced)
    }
    // Bytes after the end of the compressed stream are not accounted for.
    if stream.avail_in != 0 || left != 0 { throw Rejected(.corrupt) }
  }

  private static func isNoSpace(_ error: Error) -> Bool {
    let error = error as NSError
    if error.domain == NSPOSIXErrorDomain && error.code == Int(ENOSPC) { return true }
    if error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError { return true }
    return (error.userInfo[NSUnderlyingErrorKey] as? Error).map(isNoSpace) ?? false
  }
}
