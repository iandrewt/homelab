// What a YubiKey signs: the statement's SHA-256, length-prefixed, as statement.Challenge makes it
export async function challenge(statement) {
  const text = new TextEncoder().encode(statement);
  const prefixed = new Uint8Array(4 + text.length);
  new DataView(prefixed.buffer).setUint32(0, text.length);
  prefixed.set(text, 4);
  return new Uint8Array(await crypto.subtle.digest("SHA-256", prefixed));
}

export async function sha256Hex(bytes) {
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
  return Array.from(digest, (b) => b.toString(16).padStart(2, "0")).join("");
}

export function toBase64url(buffer) {
  let binary = "";
  for (const b of new Uint8Array(buffer)) binary += String.fromCharCode(b);
  return btoa(binary).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
}

export function fromBase64url(text) {
  const binary = atob(text.replaceAll("-", "+").replaceAll("_", "/"));
  return Uint8Array.from(binary, (c) => c.charCodeAt(0));
}
