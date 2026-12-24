import Foundation

/// Makes renames and new entries in a directory durable. Best effort: the new content is already in
/// place, so a failure here must not be reported as a failed write.
func syncDirectory(_ url: URL) {
  url.withUnsafeFileSystemRepresentation { path in
    let descriptor = open(path!, O_RDONLY)
    guard descriptor >= 0 else { return }
    defer { close(descriptor) }
    _ = fsync(descriptor)
  }
}
