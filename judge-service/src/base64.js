/**
 * Base64 decoding with fixed semantics, so a Node upgrade cannot change which bytes a data: URI resolves to.
 * Node 22.24 changed how Buffer.from(s, "base64") treats non-ASCII characters; verdicts already on chain were
 * computed with the earlier behaviour, which this function reproduces (and web/app.js decodeBase64 is identical):
 * read each UTF-16 code unit's low byte, accept the standard and URL-safe alphabets, skip anything else, and
 * stop at the first '='. Shared vectors: web/test/fixtures/base64-vectors.json.
 */
const B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
export function decodeBase64(input) {
  const s = String(input);
  const out = [];
  let buf = 0, bits = 0;
  for (let i = 0; i < s.length; i++) {
    const ch = String.fromCharCode(s.charCodeAt(i) & 0xff);
    if (ch === "=") break;
    let v = B64.indexOf(ch);
    if (ch === "-") v = 62;
    if (ch === "_") v = 63;
    if (v < 0) continue;
    buf = ((buf << 6) | v) & 0xffffff;
    bits += 6;
    if (bits >= 8) { bits -= 8; out.push((buf >> bits) & 0xff); }
  }
  return Buffer.from(out);
}
