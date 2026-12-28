package com.rnota.runtime

import com.rnota.downloader.DownloadCancellation
import com.rnota.installer.InstallCode
import com.rnota.installer.InstallProgress
import com.rnota.installer.InstallResult
import com.rnota.installer.ReleaseOffer
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import java.util.concurrent.ThreadFactory

/**
 * What the framework module does, without React types so that it can be tested. Answers are the
 * maps and values JavaScript receives. Mirrors `OtaBridge.swift`.
 *
 * No method blocks the caller, and every [done] is called exactly once, on another thread.
 */
internal class OtaBridge(
  private val runtime: () -> OtaRuntime?,
  private val emit: (Map<String, Any?>) -> Unit,
  private val installs: Executor = sharedInstalls,
  private val control: Executor = sharedControl,
  /** Loads JavaScript again; null when the host cannot choose another bundle that way. */
  private val reload: (() -> Unit)? = null,
  private val runInstall: (OtaRuntime, ReleaseOffer, DownloadCancellation, (InstallProgress) -> Unit) -> InstallResult =
    { ota, offer, cancellation, onProgress -> ota.installer.install(offer, cancellation, onProgress) },
) {
  private val cancellations = ConcurrentHashMap<String, DownloadCancellation>()

  private val eventLock = Any()
  private var open = true

  // JavaScript creates the module, so this is the launch that loaded the instance asking.
  private val launch: Int? = runtime()?.coordinator?.launchCount

  init {
    // Creating the installer cleans up after installs that an earlier process left unfinished.
    control.execute { runCatching { runtime()?.installer } }
  }

  fun install(
    offer: ReleaseOffer,
    requestId: String,
    done: (Map<String, Any?>) -> Unit,
  ) {
    // Registered before anything is handed over, so that a cancel which follows finds it.
    val cancellation = DownloadCancellation()
    cancellations[requestId] = cancellation
    installs.execute {
      val result =
        try {
          runtime()?.let { ota ->
            runInstall(ota, offer, cancellation) { report(requestId, it) }
          } ?: InstallResult(InstallCode.NOT_CONFIGURED)
        } catch (e: Exception) {
          InstallResult(InstallCode.STORAGE_ERROR, e.toString())
        } catch (e: LinkageError) {
          InstallResult(InstallCode.STORAGE_ERROR, e.toString())
        }
      cancellations.remove(requestId)
      done(
        mapOf(
          "code" to result.code.name,
          "detail" to result.detail,
          "httpStatus" to result.httpStatus?.toDouble(),
        ),
      )
    }
  }

  fun cancelInstall(requestId: String) {
    cancellations[requestId]?.cancel()
  }

  fun notifyAppReady(done: (Result<Boolean>) -> Unit) {
    control.execute { done(attempt { runtime()?.coordinator?.notifyAppReady(launch) ?: false }) }
  }

  /**
   * Reloads JavaScript if that would run something else, and answers whether it will. The answer
   * is given before the reload, which ends the instance that asked.
   */
  fun applyUpdate(done: (Result<Boolean>) -> Unit) {
    control.execute {
      val reloading =
        attempt {
          reload != null && launch != null && runtime()?.coordinator?.requestReload(launch) == true
        }
      done(reloading)
      if (reloading.getOrDefault(false)) attempt { reload?.invoke() }
    }
  }

  /** Answers whether anything changed. */
  fun rollbackToEmbedded(done: (Result<Boolean>) -> Unit) {
    control.execute { done(attempt { runtime()?.coordinator?.rollbackToEmbedded()?.performed ?: false }) }
  }

  fun rollbackToPrevious(done: (Result<Boolean>) -> Unit) {
    control.execute { done(attempt { runtime()?.coordinator?.rollbackToPrevious()?.performed ?: false }) }
  }

  /** Null when OTA is off. */
  fun currentRelease(done: (Result<Map<String, Any?>?>) -> Unit) {
    control.execute {
      done(
        attempt {
          runtime()?.let {
            mapOf(
              "running" to it.coordinator.launchedSlotId,
              "pending" to it.coordinator.store.peekState().pendingSlot,
              "runtimeVersion" to it.config.runtimeVersion,
              "binaryVersion" to it.binaryVersion,
            )
          }
        },
      )
    }
  }

  /** Null when nothing is stored, or OTA is off. */
  fun readReports(done: (Result<String?>) -> Unit) {
    control.execute { done(attempt { runtime()?.reports?.read() }) }
  }

  /** False when it was not stored. Null deletes what is there. */
  fun writeReports(
    text: String?,
    done: (Result<Boolean>) -> Unit,
  ) {
    control.execute { done(attempt { runtime()?.reports?.write(text) ?: false }) }
  }

  /**
   * The JavaScript instance is going away: nothing is emitted after this returns. An install keeps
   * running; the next instance's request is refused until it ends.
   */
  fun invalidate() {
    synchronized(eventLock) { open = false }
  }

  private fun report(
    requestId: String,
    progress: InstallProgress,
  ) {
    synchronized(eventLock) {
      if (!open) return
      emit(
        mapOf(
          "requestId" to requestId,
          "releaseId" to progress.releaseId,
          "phase" to progress.phase.name,
          "receivedBytes" to progress.receivedBytes?.toDouble(),
          "totalBytes" to progress.totalBytes?.toDouble(),
        ),
      )
    }
  }

  private inline fun <T> attempt(block: () -> T): Result<T> =
    try {
      Result.success(block())
    } catch (e: Exception) {
      Result.failure(e)
    } catch (e: LinkageError) {
      Result.failure(e)
    }

  private companion object {
    val threads = ThreadFactory { task -> Thread(task, "rnota").apply { isDaemon = true } }

    // Shared, so that reloading JavaScript does not add threads. An install is never queued: a
    // second one is refused at once. Readiness and retreats have their own thread, so that no
    // install can delay them.
    val sharedInstalls: Executor by lazy { Executors.newCachedThreadPool(threads) }
    val sharedControl: Executor by lazy { Executors.newSingleThreadExecutor(threads) }
  }
}
