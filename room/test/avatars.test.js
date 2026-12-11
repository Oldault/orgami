import { test } from "node:test";
import assert from "node:assert/strict";
import { sniffImage } from "../src/logic/avatars.js";

const bytes = (...xs) => { const b = new Uint8Array(16); b.set(xs.flat()); return b; };
const ascii = (s) => [...s].map((c) => c.charCodeAt(0));

test("a picture is known by its bytes", () => {
  assert.equal(sniffImage(bytes(0x89, 0x50, 0x4e, 0x47)), "image/png");
  assert.equal(sniffImage(bytes(0xff, 0xd8, 0xff, 0xe0)), "image/jpeg");
  assert.equal(sniffImage(bytes(ascii("RIFF"), 0, 0, 0, 0, ascii("WEBP"))), "image/webp");
});

test("anything else is refused, whatever its header said", () => {
  assert.equal(sniffImage(bytes(ascii("<svg onload=x>"))), null);
  assert.equal(sniffImage(bytes(ascii("GIF89a"))), null);
  assert.equal(sniffImage(new Uint8Array(3)), null);
  assert.equal(sniffImage(null), null);
});
