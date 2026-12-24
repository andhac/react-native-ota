import Foundation

/// Opens verification inputs without following a symlink in the last path component.
enum SafeFiles {
  static func isRegularFile(_ url: URL) -> Bool {
    url.withUnsafeFileSystemRepresentation { path in
      guard let path else { return false }
      var info = stat()
      return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }
  }

  /// Only regular files. `O_NONBLOCK` keeps a FIFO from blocking the open.
  static func openRegularFile(_ url: URL) -> FileHandle? {
    let descriptor: Int32 = url.withUnsafeFileSystemRepresentation { path in
      guard let path else { return -1 }
      return open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    }
    guard descriptor >= 0 else { return nil }
    var info = stat()
    guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
      close(descriptor)
      return nil
    }
    return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
  }

  static func readData(_ url: URL) -> Data? {
    guard let handle = openRegularFile(url) else { return nil }
    defer { try? handle.close() }
    do {
      return try handle.readToEnd() ?? Data()
    } catch {
      return nil
    }
  }
}
