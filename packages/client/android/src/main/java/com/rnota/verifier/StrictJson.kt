package com.rnota.verifier

import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction

/**
 * Strict RFC 8259 parser for signed manifests (no third-party dependency).
 *
 * Rejects everything a lenient parser would guess about: malformed UTF-8, a byte-order mark,
 * trailing commas, duplicate object keys, non-JSON whitespace, non-ASCII digits, exponent
 * notation, unpaired surrogates and nesting deeper than [MAX_DEPTH].
 * The iOS parser (`ManifestCodec.swift`) accepts exactly the same documents; both are tested
 * against `packages/protocol/fixtures/canonical-json/`.
 */
internal object StrictJson {
  /** Maximum number of nested objects / arrays, counting the root object. */
  const val MAX_DEPTH = 64

  /** @return the root object, or null if [bytes] is not an acceptable document. */
  fun parseObject(bytes: ByteArray): JsonValue.Obj? {
    val text = decodeUtf8(bytes) ?: return null
    return Parser(text).parseDocument()
  }

  /** A byte-order mark survives decoding and then fails the grammar. */
  private fun decodeUtf8(bytes: ByteArray): String? =
    try {
      Charsets.UTF_8
        .newDecoder()
        .onMalformedInput(CodingErrorAction.REPORT)
        .onUnmappableCharacter(CodingErrorAction.REPORT)
        .decode(ByteBuffer.wrap(bytes))
        .toString()
    } catch (_: CharacterCodingException) {
      null
    }

  private class Parser(private val input: String) {
    private var pos = 0

    fun parseDocument(): JsonValue.Obj? {
      skipWhitespace()
      if (peek() != '{') return null
      val root = parseObjectValue(depth = 1) ?: return null
      skipWhitespace()
      return if (pos == input.length) root else null
    }

    private fun parseValue(depth: Int): JsonValue? =
      when (peek()) {
        '"' -> parseString()?.let { JsonValue.Str(it) }
        '{' -> parseObjectValue(depth + 1)
        '[' -> parseArrayValue(depth + 1)
        't' -> parseLiteral("true", JsonValue.Bool(true))
        'f' -> parseLiteral("false", JsonValue.Bool(false))
        'n' -> parseLiteral("null", JsonValue.Null)
        else -> parseNumber()
      }

    private fun parseObjectValue(depth: Int): JsonValue.Obj? {
      if (depth > MAX_DEPTH) return null
      pos++ // {
      val entries = linkedMapOf<String, JsonValue>()
      skipWhitespace()
      if (consume('}')) return JsonValue.Obj(entries)
      while (true) {
        val key = parseString() ?: return null
        if (entries.containsKey(key)) return null
        skipWhitespace()
        if (!consume(':')) return null
        skipWhitespace()
        entries[key] = parseValue(depth) ?: return null
        skipWhitespace()
        if (consume('}')) return JsonValue.Obj(entries)
        if (!consume(',')) return null
        skipWhitespace()
      }
    }

    private fun parseArrayValue(depth: Int): JsonValue.Arr? {
      if (depth > MAX_DEPTH) return null
      pos++ // [
      val items = mutableListOf<JsonValue>()
      skipWhitespace()
      if (consume(']')) return JsonValue.Arr(items)
      while (true) {
        items.add(parseValue(depth) ?: return null)
        skipWhitespace()
        if (consume(']')) return JsonValue.Arr(items)
        if (!consume(',')) return null
        skipWhitespace()
      }
    }

    private fun parseLiteral(word: String, value: JsonValue): JsonValue? {
      if (!input.startsWith(word, pos)) return null
      pos += word.length
      return value
    }

    /** `-? (0 | [1-9][0-9]*) (. [0-9]+)?` — the token is kept verbatim. */
    private fun parseNumber(): JsonValue.Num? {
      val start = pos
      consume('-')
      if (!consume('0') && !consumeDigits()) return null
      if (consume('.') && !consumeDigits()) return null
      return JsonValue.Num(input.substring(start, pos))
    }

    private fun consumeDigits(): Boolean {
      val start = pos
      while (peek() in '0'..'9') pos++
      return pos > start
    }

    private fun parseString(): String? {
      if (!consume('"')) return null
      val out = StringBuilder()
      while (pos < input.length) {
        val ch = input[pos++]
        when {
          ch == '"' -> return out.toString()
          ch == '\\' -> if (!appendEscape(out)) return null
          ch.code < 0x20 -> return null
          else -> out.append(ch)
        }
      }
      return null
    }

    private fun appendEscape(out: StringBuilder): Boolean {
      if (pos >= input.length) return false
      when (input[pos++]) {
        '"' -> out.append('"')
        '\\' -> out.append('\\')
        '/' -> out.append('/')
        'b' -> out.append('\b')
        'f' -> out.append('\u000C')
        'n' -> out.append('\n')
        'r' -> out.append('\r')
        't' -> out.append('\t')
        'u' -> return appendUnicodeEscape(out)
        else -> return false
      }
      return true
    }

    private fun appendUnicodeEscape(out: StringBuilder): Boolean {
      val unit = readHexUnit() ?: return false
      if (unit.isLowSurrogate()) return false
      if (!unit.isHighSurrogate()) {
        out.append(unit)
        return true
      }
      if (!consume('\\') || !consume('u')) return false
      val low = readHexUnit() ?: return false
      if (!low.isLowSurrogate()) return false
      out.append(unit).append(low)
      return true
    }

    /** Exactly four ASCII hex digits. */
    private fun readHexUnit(): Char? {
      if (pos + 4 > input.length) return null
      var value = 0
      repeat(4) {
        val digit =
          when (val ch = input[pos++]) {
            in '0'..'9' -> ch - '0'
            in 'a'..'f' -> ch - 'a' + 10
            in 'A'..'F' -> ch - 'A' + 10
            else -> return null
          }
        value = value * 16 + digit
      }
      return value.toChar()
    }

    private fun skipWhitespace() {
      while (pos < input.length) {
        val ch = input[pos]
        if (ch != ' ' && ch != '\t' && ch != '\n' && ch != '\r') return
        pos++
      }
    }

    private fun peek(): Char? = input.getOrNull(pos)

    private fun consume(expected: Char): Boolean {
      if (peek() != expected) return false
      pos++
      return true
    }
  }
}
