// A member's picture, shown beside everything they and their agents say.
// Pure: what an upload may be. The bytes decide the type, not the header a
// client sent, so the room never serves something that is not an image.

export const AVATAR_MAX = 256 * 1024;

// The image type of some bytes (a Uint8Array), or null.
export function sniffImage(b) {
  if (!b || b.length < 12) return null;
  if (b[0] === 0x89 && b[1] === 0x50 && b[2] === 0x4e && b[3] === 0x47) return "image/png";
  if (b[0] === 0xff && b[1] === 0xd8 && b[2] === 0xff) return "image/jpeg";
  const ascii = (i, n) => String.fromCharCode(...b.subarray(i, i + n));
  if (ascii(0, 4) === "RIFF" && ascii(8, 4) === "WEBP") return "image/webp";
  return null;
}
