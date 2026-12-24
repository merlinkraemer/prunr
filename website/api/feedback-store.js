import { createHash } from "node:crypto";

const FEEDBACK_TTL_SECONDS = 90 * 24 * 60 * 60;
const INDEX_KEY = "feedback:received";
const MAX_INDEX_ENTRIES = 1_000;
const STORE_TIMEOUT_MS = 5_000;
const RATE_LIMIT_WINDOW_SECONDS = 15 * 60;
const RATE_LIMIT_MAX_SUBMISSIONS = 5;
const IP_RATE_LIMIT_MAX_SUBMISSIONS = 10;
const DAY_SECONDS = 24 * 60 * 60;
// Without a daily cap one address could still use up the shared limit, 10 per window at a time.
const IP_DAILY_LIMIT_MAX_SUBMISSIONS = 40;
const GLOBAL_RATE_LIMIT_MAX_SUBMISSIONS = 200;

function redisConfig() {
  const url = process.env.KV_REST_API_URL;
  const token = process.env.KV_REST_API_TOKEN;
  if (!url || !token) throw new Error("Feedback storage is not configured.");
  return { url: url.replace(/\/$/, ""), token };
}

export async function redisCommand(...command) {
  const { url, token } = redisConfig();
  const response = await fetch(url, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify(command),
    signal: AbortSignal.timeout(STORE_TIMEOUT_MS),
  });

  if (!response.ok) throw new Error(`Feedback storage request failed (${response.status}).`);
  const payload = await response.json();
  if (payload.error) throw new Error(`Feedback storage error: ${payload.error}`);
  return payload.result;
}

export async function redisTransaction(commands, timeoutMs = STORE_TIMEOUT_MS) {
  const { url, token } = redisConfig();
  const response = await fetch(`${url}/multi-exec`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify(commands),
    signal: AbortSignal.timeout(timeoutMs),
  });

  if (!response.ok) throw new Error(`Feedback storage transaction failed (${response.status}).`);
  const payload = await response.json();
  if (!Array.isArray(payload) || payload.some((entry) => entry.error)) {
    throw new Error("Feedback storage transaction failed.");
  }
}

function feedbackKey(id) {
  return `feedback:${id}`;
}

export function feedbackSummary(record) {
  const { diagnosticsBase64, ...summary } = record;
  return {
    ...summary,
    hasDiagnostics: Boolean(diagnosticsBase64),
  };
}

// Rate limit keys hold this short hash, never the address or email itself.
export function digest(value) {
  return createHash("sha256").update(value).digest("hex").slice(0, 32);
}

export function senderAddress(req) {
  const forwarded = req.headers?.["x-forwarded-for"];
  if (typeof forwarded !== "string") return "unknown";
  const ip = forwarded.split(",", 1)[0].trim().replace(/^::ffff:(?=[\d.]+$)/i, "");
  if (!/^[0-9a-f:.]{1,64}$/i.test(ip)) return "unknown";
  // IPv6: one client usually holds a whole /64, so limit by that prefix.
  if (ip.includes(":")) {
    const [head, tail = ""] = ip.toLowerCase().split("::");
    const left = head ? head.split(":") : [];
    const right = tail ? tail.split(":") : [];
    const groups = ip.includes("::") ? [...left, ...Array(Math.max(0, 8 - left.length - right.length)).fill("0"), ...right] : left;
    return groups.slice(0, 4).map((g) => g.replace(/^0+(?=.)/, "")).join(":") + "::/64";
  }
  return ip;
}

async function hit(key, windowSeconds, max) {
  // SET NX EX seeds the window with its TTL first; INCR keeps that TTL, so no key outlives its window.
  await redisCommand("SET", key, 0, "EX", windowSeconds, "NX");
  const count = Number(await redisCommand("INCR", key));
  if (count <= max) return 0;
  const ttl = Number(await redisCommand("TTL", key));
  // The key can expire between SET and INCR, leaving INCR's fresh key without a TTL: repair it.
  if (ttl < 0) await redisCommand("EXPIRE", key, windowSeconds);
  return ttl > 0 ? ttl : windowSeconds;
}

// Takes [key, windowSeconds, max] and returns 0 when all allow it, otherwise the Retry-After seconds.
// Checked in order, stopping at the first refusal, so list the shared limit last:
// a refused sender then never counts toward it and cannot exhaust it for everyone.
export async function firstRefusal(limits) {
  for (const [key, windowSeconds, max] of limits) {
    const wait = await hit(key, windowSeconds, max);
    if (wait === 0) continue;
    if (key.endsWith(":global")) console.error(`Shared limit reached, refusing everyone for ${wait}s:`, key);
    return wait;
  }
  return 0;
}

export function checkSubmissionRateLimit(installId, address) {
  const sender = digest(address);
  return firstRefusal([
    [`feedback:rate:install:${installId}`, RATE_LIMIT_WINDOW_SECONDS, RATE_LIMIT_MAX_SUBMISSIONS],
    [`feedback:rate:ip:${sender}`, RATE_LIMIT_WINDOW_SECONDS, IP_RATE_LIMIT_MAX_SUBMISSIONS],
    [`feedback:rate:ip-day:${sender}`, DAY_SECONDS, IP_DAILY_LIMIT_MAX_SUBMISSIONS],
    ["feedback:rate:global", DAY_SECONDS, GLOBAL_RATE_LIMIT_MAX_SUBMISSIONS],
  ]);
}

export async function createFeedback(record) {
  const key = feedbackKey(record.id);
  await redisTransaction([
    ["SET", key, JSON.stringify(record), "EX", FEEDBACK_TTL_SECONDS],
    ["ZADD", INDEX_KEY, Date.parse(record.receivedAt), record.id],
    ["ZREMRANGEBYSCORE", INDEX_KEY, 0, Date.parse(record.receivedAt) - FEEDBACK_TTL_SECONDS * 1000],
    ["ZREMRANGEBYRANK", INDEX_KEY, 0, -(MAX_INDEX_ENTRIES + 1)],
  ]);
}

export async function getFeedback(id) {
  const value = await redisCommand("GET", feedbackKey(id));
  return value ? JSON.parse(value) : null;
}

export async function listFeedback({ cursor = 0, limit = 25, status = null }) {
  const feedback = [];
  let offset = cursor;
  while (feedback.length < limit) {
    const remaining = limit - feedback.length;
    const ids = await redisCommand("ZREVRANGE", INDEX_KEY, offset, offset + remaining - 1);
    if (ids.length === 0) break;
    offset += ids.length;
    const records = (await Promise.all(ids.map(getFeedback))).filter(Boolean);
    feedback.push(...records.filter((record) => !status || record.status === status).map(feedbackSummary));
    if (ids.length < remaining) break;
  }
  const total = await redisCommand("ZCARD", INDEX_KEY);
  return {
    feedback,
    nextCursor: offset < total ? offset : null,
  };
}

export async function updateFeedback(id, changes) {
  const record = await getFeedback(id);
  if (!record) return null;
  const updated = { ...record, ...changes, updatedAt: new Date().toISOString() };
  // XX: a record that expired since the read must not come back without an expiry.
  const saved = await redisCommand("SET", feedbackKey(id), JSON.stringify(updated), "XX", "KEEPTTL");
  return saved ? updated : null;
}

export async function updateNotificationStatus(id, notificationStatus) {
  const script = [
    "local value = redis.call('GET', KEYS[1])",
    "if not value then return 0 end",
    "local record = cjson.decode(value)",
    "record.notificationStatus = ARGV[1]",
    "record.updatedAt = ARGV[2]",
    "redis.call('SET', KEYS[1], cjson.encode(record), 'KEEPTTL')",
    "return 1",
  ].join("\n");
  return redisCommand("EVAL", script, 1, feedbackKey(id), notificationStatus, new Date().toISOString());
}
