package com.rnota.downloader

import java.io.Closeable
import java.io.InputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.concurrent.thread

/** A raw-socket HTTP server, so tests can drop, stall and lie about lengths. */
internal class FaultServer : Closeable {
  class Seen(
    val path: String,
    /** Header names in lower case. */
    val headers: Map<String, String>,
  )

  class Reply(
    val status: Int = 200,
    val headers: Map<String, String> = emptyMap(),
    val body: ByteArray = ByteArray(0),
    /** Null sends no Content-Length, so the body ends when the connection closes. */
    val declaredLength: Int? = body.size,
    /** Fewer than the body size cuts the response short. */
    val sendBytes: Int = body.size,
    /** Keeps the connection open after sending, until the client gives up. */
    val stall: Boolean = false,
  )

  val requests = CopyOnWriteArrayList<Seen>()

  private val server = ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"))
  private val sockets = CopyOnWriteArrayList<Socket>()

  @Volatile
  private var script: List<(Seen) -> Reply> = emptyList()

  val url = "http://127.0.0.1:${server.localPort}/package.zip"

  init {
    thread(isDaemon = true) {
      while (!server.isClosed) {
        val socket = runCatching { server.accept() }.getOrNull() ?: break
        sockets.add(socket)
        thread(isDaemon = true) { runCatching { serve(socket) } }
      }
    }
  }

  /** One handler per request, in order; the last one repeats. */
  fun respond(vararg replies: (Seen) -> Reply) {
    requests.clear()
    script = replies.toList()
  }

  override fun close() {
    server.close()
    sockets.forEach { runCatching { it.close() } }
  }

  private fun serve(socket: Socket) {
    socket.use {
      val input = socket.getInputStream()
      val lines = readHead(input).split("\r\n").filter { line -> line.isNotEmpty() }
      val seen =
        Seen(
          path = lines.first().split(' ')[1],
          headers =
            lines.drop(1).associate { line ->
              line.substringBefore(':').trim().lowercase() to line.substringAfter(':').trim()
            },
        )
      val index = synchronized(requests) { requests.add(seen).let { requests.size - 1 } }
      val reply = script[minOf(index, script.size - 1)](seen)

      val head =
        buildString {
          append("HTTP/1.1 ${reply.status} Test\r\n")
          append("Connection: close\r\n")
          reply.declaredLength?.let { length -> append("Content-Length: $length\r\n") }
          reply.headers.forEach { (name, value) -> append("$name: $value\r\n") }
          append("\r\n")
        }
      val output = socket.getOutputStream()
      output.write(head.toByteArray(Charsets.ISO_8859_1))
      output.write(reply.body, 0, reply.sendBytes)
      output.flush()
      if (reply.stall) {
        while (input.read() >= 0) {
          // Nothing more is expected; this returns when the client closes.
        }
      }
    }
  }

  private fun readHead(input: InputStream): String {
    val head = StringBuilder()
    while (!head.endsWith("\r\n\r\n")) {
      val next = input.read()
      if (next < 0) break
      head.append(next.toChar())
    }
    return head.toString()
  }
}
