package com.rnota.downloader

import com.rnota.store.FileIo
import com.rnota.store.usableBytes
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/**
 * What to download. [id] is the release id; it names `downloads/<id>/`.
 * [expectedSize] is the manifest's `packageSize`.
 */
internal data class DownloadRequest(
  val id: String,
  val url: String,
  val expectedSize: Long,
  /** Space that will be needed once the package is complete, checked before downloading. */
  val reservedBytes: Long = 0,
)

/**
 * @property maxAttempts Requests made by one [OtaDownloader.download] call before it gives up.
 * @property idleTimeoutMillis Longest wait for the next bytes before the attempt is abandoned.
 * @property allowInsecureHttp Permits `http://`. For local development and tests only.
 * @property insecureHttpLoopbackOnly Narrows [allowInsecureHttp] to the device itself.
 * @property maxPackageSize Largest [DownloadRequest.expectedSize] accepted.
 * @property freeSpaceReserve Bytes that must stay free beyond what a request still has to write.
 * @property freeSpace Usable bytes on the volume holding a directory, which may not exist yet.
 *   Null when unknown, in which case the download goes ahead.
 * @property pause Waits between attempts; returns early when cancelled.
 */
internal data class DownloadConfig(
  val otaDirectory: File,
  val maxAttempts: Int = 5,
  val initialBackoffMillis: Long = 1_000,
  val maxBackoffMillis: Long = 30_000,
  val connectTimeoutMillis: Int = 15_000,
  val idleTimeoutMillis: Int = 30_000,
  val allowInsecureHttp: Boolean = false,
  val insecureHttpLoopbackOnly: Boolean = false,
  val maxPackageSize: Long = 200L * 1024 * 1024,
  val freeSpaceReserve: Long = 50L * 1024 * 1024,
  val freeSpace: (File) -> Long? = ::usableBytes,
  val fileIo: FileIo = FileIo.DEFAULT,
  val pause: (Long, DownloadCancellation) -> Unit = { millis, cancellation -> cancellation.await(millis) },
) {
  init {
    require(maxAttempts >= 1) { "maxAttempts must be >= 1" }
    require(initialBackoffMillis >= 0 && maxBackoffMillis >= initialBackoffMillis) { "invalid backoff" }
    // Zero would mean "wait forever" to the HTTP stack.
    require(connectTimeoutMillis > 0 && idleTimeoutMillis > 0) { "timeouts must be positive" }
    require(maxPackageSize > 0 && freeSpaceReserve >= 0) { "invalid size limits" }
  }
}

internal enum class DownloadFailureReason {
  NONE,
  /** Bad id, size or URL. */
  INVALID_REQUEST,
  /** Plain HTTP, directly or through a redirect. */
  INSECURE_URL,
  ALREADY_IN_PROGRESS,
  CANCELLED,
  /** Connection failure, stall or truncated body. */
  NETWORK,
  HTTP_STATUS,
  UNEXPECTED_CONTENT_TYPE,
  /** The server's length or range does not match [DownloadRequest.expectedSize]. */
  SIZE_MISMATCH,
  /** More bytes than [DownloadRequest.expectedSize], or that size is above the maximum. */
  TOO_LARGE,
  DISK_FULL,
  IO_FAILURE,
}

/**
 * Outcome of [OtaDownloader.download]. [file] is set only on success. The bytes are **not**
 * verified: hashes and signatures are the Verifier's job.
 */
internal data class DownloadResult(
  val reason: DownloadFailureReason,
  val file: File?,
  val attempts: Int,
  val httpStatus: Int? = null,
) {
  val isComplete: Boolean get() = reason == DownloadFailureReason.NONE
}

/**
 * Cancels one download from any thread, without blocking it. The partial file is kept for a later
 * resume. A read that is waiting on a silent server may only end at the idle timeout.
 */
internal class DownloadCancellation {
  private val latch = CountDownLatch(1)

  @Volatile
  private var abort: (() -> Unit)? = null

  val isCancelled: Boolean get() = latch.count == 0L

  fun cancel() {
    latch.countDown()
    runAbort()
  }

  /** Waits up to [millis]; true if cancelled. */
  fun await(millis: Long): Boolean = latch.await(millis, TimeUnit.MILLISECONDS)

  internal fun onCancel(block: (() -> Unit)?) {
    abort = block
    if (isCancelled) {
      runAbort()
    }
  }

  private fun runAbort() {
    val block = abort ?: return
    // On some runtimes disconnect() waits for the blocked read, so never run it on the caller.
    thread(isDaemon = true) {
      try {
        block()
      } catch (_: Exception) {
        // Best effort: the download loop also checks isCancelled.
      }
    }
  }
}
