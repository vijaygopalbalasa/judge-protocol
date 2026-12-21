import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { decodeBase64 } from "../src/base64.js";
import { decodeDataUri } from "../src/evidence.js";

const { vectors } = JSON.parse(readFileSync(new URL("../../web/test/fixtures/base64-vectors.json", import.meta.url), "utf8"));

test("service base64 decoding matches the pinned vectors whatever the Node version", () => {
  for (const [s, hex] of vectors) assert.equal(decodeBase64(s).toString("hex"), hex, JSON.stringify(s));
});

test("data: URIs with non-ASCII base64 resolve through the pinned decoder", () => {
  const b64 = "SGVsbG8gd29ybGQhŁŁŁ=";
  assert.equal(decodeDataUri(`data:text/plain;base64,${b64}`).toString("hex"), decodeBase64(b64).toString("hex"));
  assert.equal(decodeDataUri("data:text/plain;base64,SGk=").toString("utf8"), "Hi");
});
