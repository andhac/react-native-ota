package com.rnota.downloader

import java.net.URL

/** Whether a URL can only reach the device itself. Judged from the text, without a lookup. */
internal object Loopback {
  private val IPV4 = Regex("127(\\.(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])){3}")

  fun matches(url: URL): Boolean {
    // URL parsers disagree about user names and backslashes, so which host is meant is unclear.
    if (url.userInfo != null || '\\' in url.toString()) return false
    val host = url.host
    return host.equals("localhost", ignoreCase = true) || host == "[::1]" || IPV4.matches(host)
  }
}
