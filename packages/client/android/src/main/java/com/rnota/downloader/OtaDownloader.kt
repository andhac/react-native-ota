package com.rnota.downloader

import com.rnota.store.BundleStoreException
import com.rnota.store.OtaPaths
import com.rnota.store.OtaStateCodec
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.MalformedURLException
import java.net.URL

/**
 * M4 — Downloader core (Android).
 *
 * Fetches one package into `<ota>/downloads/<id>/`, resuming with HTTP Range where it is safe.
 * It never touches `state.json` or `slots/`, and does not verify what it fetched.
 *
 * [download] blocks; call it from a worker thread. Background scheduling (WorkManager) is not
 * part of this class.
 */
internal class OtaDownloader(
  private val config: DownloadConfig,
) {
  private val downloadsDir = File(config.otaDirectory, OtaPaths.DOWNLOADS_DIR_NAME)

  /** Where [download] leaves a completed package. */
  fun packageFile(id: String): File = File(directory(id), PACKAGE_NAME)

  /** Never throws. */
  fun download(
    request: DownloadRequest,
    cancellation: DownloadCancellation = DownloadCancellation(),
    onProgress: ((received: Long, expected: Long) -> Unit)? = null,
  ): DownloadResult {
    invalidReason(request)?.let { return DownloadResult(it, null, 0) }
    val key = directory(request.id).absolutePath
    if (!claim(key)) {
      return DownloadResult(DownloadFailureReason.ALREADY_IN_PROGRESS, null, 0)
    }
    return try {
      run(request, cancellation, onProgress)
    } finally {
      release(key)
    }
  }

  /**
   * Removes the partial or completed package for [id]. Returns false, and removes nothing, while
   * a download of it is running.
   */
  fun discard(id: String): Boolean {
    if (!OtaStateCodec.isValidSlotId(id)) {
      throw BundleStoreException.InvalidSlotId(id)
    }
    return synchronized(active) {
      val directory = directory(id)
      if (directory.absolutePath in active) {
        false
      } else {
        delete(directory)
        true
      }
    }
  }

  /** Removes every download whose id is not in [keep], except running ones. Returns their names. */
  fun prune(keep: Set<String>): List<String> =
    synchronized(active) {
      val stale =
        config.fileIo.listNames(downloadsDir)
          .filter { it !in keep && File(downloadsDir, it).absolutePath !in active }
          .sorted()
      stale.forEach { delete(File(downloadsDir, it)) }
      stale
    }

  // region transfer

  private class Failure(
    val reason: DownloadFailureReason,
    val retryable: Boolean = false,
    val httpStatus: Int? = null,
  ) : Exception(reason.name)

  private class Resume(
    val offset: Long,
    val etag: String,
    val lastModified: String,
  ) {
    /** A weak ETag cannot be used with If-Range. */
    val validator: String
      get() = etag.takeUnless { it.startsWith("W/") }.orEmpty().ifEmpty { lastModified }
  }

  private fun run(
    request: DownloadRequest,
    cancellation: DownloadCancellation,
    onProgress: ((Long, Long) -> Unit)?,
  ): DownloadResult {
    var attempts = 0
    while (true) {
      try {
        throwIfCancelled(cancellation)
        completed(request)?.let {
          onProgress?.invoke(request.expectedSize, request.expectedSize)
          return DownloadResult(DownloadFailureReason.NONE, it, attempts)
        }
        val resume = onDisk(request.id) { usableResume(request) }
        requireSpace(request, resume)
        attempts++
        attempt(request, resume, cancellation, onProgress)
      } catch (failure: Failure) {
        if (!failure.retryable || attempts >= config.maxAttempts) {
          return DownloadResult(failure.reason, null, attempts, failure.httpStatus)
        }
        try {
          config.pause(backoffMillis(attempts), cancellation)
        } catch (_: InterruptedException) {
          Thread.currentThread().interrupt()
          return DownloadResult(DownloadFailureReason.CANCELLED, null, attempts)
        }
      } catch (_: Exception) {
        // Closing a connection from another thread can surface as any runtime exception.
        val reason =
          if (cancellation.isCancelled) {
            DownloadFailureReason.CANCELLED
          } else {
            DownloadFailureReason.IO_FAILURE
          }
        return DownloadResult(reason, null, attempts)
      }
    }
  }

  /** The finished package, promoting a partial that already has every byte. */
  private fun completed(request: DownloadRequest): File? =
    onDisk(request.id) {
      val done = packageFile(request.id)
      val part = partFile(request.id)
      when {
        done.isFile && done.length() == request.expectedSize -> done
        part.isFile && part.length() == request.expectedSize &&
          readResume(request)?.offset == request.expectedSize -> finish(request.id)
        else -> {
          if (done.exists()) delete(done)
          null
        }
      }
    }

  /**
   * Fails before a request when what is left to write would not fit. The partial is kept, so the
   * download resumes once space has been freed.
   */
  private fun requireSpace(
    request: DownloadRequest,
    resume: Resume?,
  ) {
    val free =
      try {
        config.freeSpace(directory(request.id))
      } catch (_: Exception) {
        null
      } ?: return
    val remaining = request.expectedSize - (resume?.offset ?: 0L)
    if (free - config.freeSpaceReserve - request.reservedBytes < remaining) {
      throw Failure(DownloadFailureReason.DISK_FULL)
    }
  }

  /** One request, following redirects. Returns once the package is complete. */
  private fun attempt(
    request: DownloadRequest,
    resume: Resume?,
    cancellation: DownloadCancellation,
    onProgress: ((Long, Long) -> Unit)?,
  ) {
    var url = URL(request.url)
    var redirects = 0
    while (true) {
      var connection: HttpURLConnection? = null
      try {
        val open = url.openConnection() as HttpURLConnection
        connection = open
        open.instanceFollowRedirects = false
        open.useCaches = false
        open.connectTimeout = config.connectTimeoutMillis
        open.readTimeout = config.idleTimeoutMillis
        // Transparent compression would hide the real length and break byte ranges.
        open.setRequestProperty("Accept-Encoding", "identity")
        if (resume != null) {
          open.setRequestProperty("Range", "bytes=${resume.offset}-")
          open.setRequestProperty("If-Range", resume.validator)
        }
        cancellation.onCancel { open.disconnect() }
        throwIfCancelled(cancellation)

        val status = open.responseCode
        if (status in REDIRECTS) {
          url = redirectTarget(url, open.getHeaderField("Location"), ++redirects, status)
          continue
        }
        receive(open, status, request, resume, cancellation, onProgress)
        return
      } catch (e: IOException) {
        throwIfCancelled(cancellation)
        throw Failure(DownloadFailureReason.NETWORK, retryable = true)
      } finally {
        cancellation.onCancel(null)
        connection?.disconnect()
      }
    }
  }

  private fun redirectTarget(
    from: URL,
    location: String?,
    redirects: Int,
    status: Int,
  ): URL {
    if (location == null || redirects > MAX_REDIRECTS) {
      throw Failure(DownloadFailureReason.HTTP_STATUS, httpStatus = status)
    }
    val target =
      try {
        URL(from, location)
      } catch (_: MalformedURLException) {
        throw Failure(DownloadFailureReason.INVALID_REQUEST)
      }
    urlProblem(target)?.let { throw Failure(it) }
    return target
  }

  private fun receive(
    connection: HttpURLConnection,
    status: Int,
    request: DownloadRequest,
    resume: Resume?,
    cancellation: DownloadCancellation,
    onProgress: ((Long, Long) -> Unit)?,
  ) {
    if (status == 416) {
      onDisk(request.id) { deletePartial(request.id) }
      throw Failure(DownloadFailureReason.HTTP_STATUS, retryable = true, httpStatus = status)
    }
    if (status != 200 && status != 206) {
      throw Failure(DownloadFailureReason.HTTP_STATUS, status in TRANSIENT_STATUSES, status)
    }
    // Checked before anything is written, so a captive portal page cannot damage a partial.
    if (isErrorPage(connection.contentType)) {
      throw Failure(DownloadFailureReason.UNEXPECTED_CONTENT_TYPE, httpStatus = status)
    }

    val offset =
      if (status == 206) {
        if (resume == null || !continues(connection, request, resume)) {
          onDisk(request.id) { deletePartial(request.id) }
          throw Failure(DownloadFailureReason.SIZE_MISMATCH, retryable = true, httpStatus = status)
        }
        resume.offset
      } else {
        // A new download, or the server ignored the range or the file changed: start again.
        0L
      }

    val declared = connection.getHeaderFieldLong("Content-Length", -1L)
    val remaining = request.expectedSize - offset
    if (declared > remaining) {
      throw Failure(DownloadFailureReason.TOO_LARGE, httpStatus = status)
    }
    if (declared in 0 until remaining) {
      throw Failure(DownloadFailureReason.SIZE_MISMATCH, httpStatus = status)
    }

    if (offset == 0L) {
      onDisk(request.id) {
        deletePartial(request.id)
        writeResume(
          request,
          connection.getHeaderField("ETag").orEmpty(),
          connection.getHeaderField("Last-Modified").orEmpty(),
        )
      }
    }
    stream(connection, request, offset, cancellation, onProgress)
  }

  private fun stream(
    connection: HttpURLConnection,
    request: DownloadRequest,
    offset: Long,
    cancellation: DownloadCancellation,
    onProgress: ((Long, Long) -> Unit)?,
  ) {
    val input = connection.inputStream
    var received = offset
    val output = onDisk(request.id) { FileOutputStream(partFile(request.id), offset > 0) }
    output.use {
      val buffer = ByteArray(BUFFER_SIZE)
      while (true) {
        val count = input.read(buffer)
        throwIfCancelled(cancellation)
        if (count < 0) break
        if (received + count > request.expectedSize) {
          onDisk(request.id) { deletePartial(request.id) }
          throw Failure(DownloadFailureReason.TOO_LARGE)
        }
        onDisk(request.id) { output.write(buffer, 0, count) }
        received += count
        onProgress?.invoke(received, request.expectedSize)
      }
      onDisk(request.id) { output.fd.sync() }
    }
    throwIfCancelled(cancellation)
    if (received < request.expectedSize) {
      throw Failure(DownloadFailureReason.NETWORK, retryable = true)
    }
    onDisk(request.id) { finish(request.id) }
  }

  /** A 206 must be exactly the missing tail of the same file. */
  private fun continues(
    connection: HttpURLConnection,
    request: DownloadRequest,
    resume: Resume,
  ): Boolean {
    val range = CONTENT_RANGE.matchEntire(connection.getHeaderField("Content-Range").orEmpty())
    val (first, last, total) = range?.destructured ?: return false
    if (first.toLongOrNull() != resume.offset ||
      last.toLongOrNull() != request.expectedSize - 1 ||
      total.toLongOrNull() != request.expectedSize
    ) {
      return false
    }
    // Some servers honour Range but ignore If-Range.
    val header = if (resume.validator == resume.etag) "ETag" else "Last-Modified"
    val current = connection.getHeaderField(header)
    return current == null || current == resume.validator
  }

  // endregion

  // region disk

  private fun directory(id: String): File = File(downloadsDir, id)

  private fun partFile(id: String): File = File(directory(id), PART_NAME)

  private fun resumeFile(id: String): File = File(directory(id), RESUME_NAME)

  /** The partial to continue, or null after removing one that cannot be continued safely. */
  private fun usableResume(request: DownloadRequest): Resume? {
    val resume = readResume(request)
    if (resume != null && resume.offset in 1 until request.expectedSize && resume.validator.isNotEmpty()) {
      return resume
    }
    deletePartial(request.id)
    return null
  }

  private fun readResume(request: DownloadRequest): Resume? {
    val part = partFile(request.id)
    val meta = resumeFile(request.id)
    if (!part.isFile || !meta.isFile) return null
    val lines = String(config.fileIo.readBytes(meta), Charsets.UTF_8).split('\n')
    if (lines.size < 3 || lines[0].toLongOrNull() != request.expectedSize) return null
    return Resume(part.length(), lines[1], lines[2])
  }

  private fun writeResume(
    request: DownloadRequest,
    etag: String,
    lastModified: String,
  ) {
    val directory = directory(request.id)
    if (!config.fileIo.mkdir(directory)) {
      throw IOException("Cannot create $directory")
    }
    config.fileIo.writeAtomic(
      resumeFile(request.id),
      File(directory, "$RESUME_NAME.tmp"),
      "${request.expectedSize}\n$etag\n$lastModified\n".toByteArray(Charsets.UTF_8),
    )
  }

  private fun finish(id: String): File {
    val done = packageFile(id)
    if (!config.fileIo.rename(partFile(id), done)) {
      throw IOException("Cannot move the completed download into place")
    }
    delete(resumeFile(id))
    return done
  }

  private fun deletePartial(id: String) {
    delete(partFile(id))
    delete(resumeFile(id))
  }

  private fun delete(file: File) {
    if (config.fileIo.exists(file) && !config.fileIo.deleteRecursively(file)) {
      throw BundleStoreException.IoFailure("Cannot delete ${file.name}")
    }
  }

  /** Turns a filesystem error into a failure, so it is not mistaken for a network error. */
  private inline fun <T> onDisk(
    id: String,
    block: () -> T,
  ): T =
    try {
      block()
    } catch (e: Exception) {
      if (e is BundleStoreException.DiskFull || isNoSpace(e)) {
        // Give the space back to the host app.
        runCatching { deletePartial(id) }
        throw Failure(DownloadFailureReason.DISK_FULL)
      }
      throw Failure(DownloadFailureReason.IO_FAILURE)
    }

  private fun isNoSpace(e: Exception): Boolean {
    val message = e.message?.lowercase().orEmpty()
    return e is IOException && ("no space" in message || "enospc" in message)
  }

  // endregion

  // region rules

  private fun invalidReason(request: DownloadRequest): DownloadFailureReason? {
    if (!OtaStateCodec.isValidSlotId(request.id) || request.expectedSize <= 0 || request.reservedBytes < 0) {
      return DownloadFailureReason.INVALID_REQUEST
    }
    if (request.expectedSize > config.maxPackageSize) {
      return DownloadFailureReason.TOO_LARGE
    }
    return try {
      urlProblem(URL(request.url))
    } catch (_: MalformedURLException) {
      DownloadFailureReason.INVALID_REQUEST
    }
  }

  private fun urlProblem(url: URL): DownloadFailureReason? =
    when {
      url.host.isNullOrEmpty() -> DownloadFailureReason.INVALID_REQUEST
      url.protocol == "https" -> null
      url.protocol != "http" -> DownloadFailureReason.INVALID_REQUEST
      config.allowInsecureHttp && (!config.insecureHttpLoopbackOnly || Loopback.matches(url)) -> null
      else -> DownloadFailureReason.INSECURE_URL
    }

  /** Error pages and captive portals answer with text or an API body, never a package. */
  private fun isErrorPage(contentType: String?): Boolean {
    val type = contentType?.substringBefore(';')?.trim()?.lowercase() ?: return false
    return type.startsWith("text/") || type in ERROR_PAGE_TYPES
  }

  private fun backoffMillis(attempts: Int): Long {
    var delay = config.initialBackoffMillis
    repeat(attempts - 1) {
      delay = minOf(delay * 2, config.maxBackoffMillis)
    }
    return delay
  }

  private fun throwIfCancelled(cancellation: DownloadCancellation) {
    if (cancellation.isCancelled) {
      throw Failure(DownloadFailureReason.CANCELLED)
    }
  }

  // endregion

  private companion object {
    const val PACKAGE_NAME = "package.zip"
    const val PART_NAME = "package.zip.part"
    const val RESUME_NAME = "resume"
    const val BUFFER_SIZE = 64 * 1024
    const val MAX_REDIRECTS = 5
    val REDIRECTS = setOf(301, 302, 303, 307, 308)
    val TRANSIENT_STATUSES = setOf(408, 429, 500, 502, 503, 504)
    val ERROR_PAGE_TYPES = setOf("application/json", "application/xml", "application/xhtml+xml")
    val CONTENT_RANGE = Regex("""bytes (\d+)-(\d+)/(\d+)""")

    /** Downloads running in this process, so two callers cannot write the same files. */
    val active = mutableSetOf<String>()

    fun claim(key: String): Boolean = synchronized(active) { active.add(key) }

    fun release(key: String) {
      synchronized(active) { active.remove(key) }
    }
  }
}
