import { createHash, timingSafeEqual } from "node:crypto";

function digest(value) {
  return createHash("sha256").update(value, "utf8").digest();
}

export function safeEqual(provided, expected) {
  if (typeof provided !== "string" || typeof expected !== "string") return false;
  return timingSafeEqual(digest(provided), digest(expected));
}
