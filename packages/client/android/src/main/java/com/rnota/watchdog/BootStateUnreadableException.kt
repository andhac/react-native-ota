package com.rnota.watchdog

/**
 * `boot.json` exists but cannot be read. Nothing is written over it, so the counters, the
 * confirmed slot and a due rollback survive until it can be read again.
 */
internal class BootStateUnreadableException(
  cause: Throwable? = null,
) : Exception("Cannot read boot.json", cause)
