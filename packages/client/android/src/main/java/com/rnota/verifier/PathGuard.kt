package com.rnota.verifier

import java.io.File

/**
 * Ensures verification targets stay inside a required allowed directory (path traversal defense).
 */
internal object PathGuard {
  /**
   * @return [target] with symlinks resolved if it stays inside [allowedRoot], else null.
   * Callers must read the returned file, not [target], so the checked path is the opened one.
   */
  fun resolveUnderRoot(
    target: File,
    allowedRoot: File,
  ): File? {
    return try {
      val root = SafeFiles.canonicalFile(allowedRoot)
      val resolved = SafeFiles.canonicalFile(target)
      // Compares whole path components, so `/a/bc` is not under `/a/b`.
      if (resolved.startsWith(root)) resolved else null
    } catch (_: Exception) {
      null
    }
  }

  /**
   * True for a canonical `/`-separated relative path. Rejects empty, `.` and `..` segments
   * (so also absolute paths), backslashes and NUL. Names such as `image..old.png` are valid.
   */
  fun isSafeRelativePath(path: String): Boolean =
    !path.contains('\\') &&
      !path.contains('\u0000') &&
      path.split('/').none { it.isEmpty() || it == "." || it == ".." }
}
