// The canonical form a manifest is signed in: BUNDLE_VERIFIER.md, "Signature payload".
// The fixtures in packages/protocol/fixtures/canonical-json hold this to what the devices do.

const MAX_DEPTH = 64;
const SPACE = /[ \t\n\r]*/y;
const NUMBER = /-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?/y;
const HEX4 = /^[0-9a-fA-F]{4}$/;
const ESCAPES = { '"': '"', '\\': '\\', '/': '/', b: '\b', f: '\f', n: '\n', r: '\r', t: '\t' };

/**
 * The canonical text of a JSON object, given as bytes or a string. Throws `SyntaxError` for
 * anything the devices would refuse. Numbers keep the digits they were written with.
 */
export function canonicalize(input) {
  const text =
    typeof input === 'string'
      ? input
      : // A byte-order mark is kept, and then refused like any other stray character.
        new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(input);
  let at = 0;

  const fail = (what) => {
    throw new SyntaxError(`${what} at offset ${at}`);
  };
  const skipSpace = () => {
    SPACE.lastIndex = at;
    SPACE.exec(text);
    at = SPACE.lastIndex;
  };
  const take = (char) => {
    skipSpace();
    if (text[at] !== char) return false;
    at += 1;
    return true;
  };

  function readString() {
    if (!take('"')) fail('expected a string');
    let value = '';
    for (;;) {
      const char = text[at];
      if (char === undefined) fail('unterminated string');
      at += 1;
      if (char === '"') break;
      if (char < ' ') fail('control character in a string');
      if (char !== '\\') {
        value += char;
        continue;
      }
      const escape = text[at];
      at += 1;
      if (escape === 'u') {
        const hex = text.slice(at, at + 4);
        if (!HEX4.test(hex)) fail('bad \\u escape');
        value += String.fromCharCode(Number.parseInt(hex, 16));
        at += 4;
      } else if (Object.hasOwn(ESCAPES, escape)) {
        value += ESCAPES[escape];
      } else {
        fail('unknown escape');
      }
    }
    if (!value.isWellFormed()) fail('unpaired surrogate');
    return value;
  }

  function readObject(depth) {
    const members = new Map();
    if (!take('}')) {
      do {
        const key = readString();
        if (members.has(key)) fail('duplicate key');
        if (!take(':')) fail('expected ":"');
        members.set(key, readValue(depth));
      } while (take(','));
      if (!take('}')) fail('expected "}"');
    }
    // Keys sort by code point, which is the order of their UTF-8 bytes.
    const keys = [...members.keys()].sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)));
    return `{${keys.map((key) => `${JSON.stringify(key)}:${members.get(key)}`).join(',')}}`;
  }

  function readArray(depth) {
    const items = [];
    if (!take(']')) {
      do items.push(readValue(depth));
      while (take(','));
      if (!take(']')) fail('expected "]"');
    }
    return `[${items.join(',')}]`;
  }

  /** `depth` counts the containers around the value. */
  function readValue(depth) {
    skipSpace();
    const char = text[at];
    if (char === '{' || char === '[') {
      if (depth === MAX_DEPTH) fail('nested too deeply');
      at += 1;
      return char === '{' ? readObject(depth + 1) : readArray(depth + 1);
    }
    if (char === '"') return JSON.stringify(readString());
    for (const word of ['true', 'false', 'null']) {
      if (text.startsWith(word, at)) {
        at += word.length;
        return word;
      }
    }
    NUMBER.lastIndex = at;
    const number = NUMBER.exec(text);
    if (number === null) fail('unexpected input');
    at = NUMBER.lastIndex;
    return number[0];
  }

  skipSpace();
  if (text[at] !== '{') fail('the root must be an object');
  const canonical = readValue(0);
  skipSpace();
  if (at !== text.length) fail('content after the object');
  return canonical;
}
