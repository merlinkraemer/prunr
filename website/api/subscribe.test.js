import assert from "node:assert/strict";
import test from "node:test";

import subscribeHandler from "./subscribe.js";

const brevoCalls = [];

global.fetch = async (url, options = {}) => {
  brevoCalls.push({ url, body: JSON.parse(options.body) });
  return { ok: true, status: 201, json: async () => ({}) };
};

process.env.BREVO_API_KEY = "brevo-key";
process.env.BREVO_SENDER_EMAIL = "sender@example.test";

function response() {
  return {
    headers: {},
    statusCode: null,
    body: null,
    setHeader(name, value) { this.headers[name] = value; },
    status(code) { this.statusCode = code; return this; },
    json(body) { this.body = body; return this; },
    end() { return this; },
  };
}

async function subscribe(body) {
  brevoCalls.length = 0;
  const res = response();
  await subscribeHandler({ method: "POST", headers: {}, body }, res);
  return res;
}

test("subscribe rejects oversized emails quickly instead of backtracking", async () => {
  const started = Date.now();
  const res = await subscribe({ email: "a@" + ".".repeat(60_000) + " " });
  assert.equal(res.statusCode, 400);
  assert.ok(Date.now() - started < 1_000);
  assert.equal(brevoCalls.length, 0);
});

test("subscribe escapes the email in the owner notification html", async () => {
  const res = await subscribe({ email: "<img/src=x/onerror=alert(1)>@example.test" });
  assert.equal(res.statusCode, 200);
  const notification = brevoCalls.find((call) => call.body.subject?.startsWith("Prunr alpha signup"));
  assert.ok(notification);
  assert.equal(notification.body.htmlContent.includes("<img"), false);
  assert.ok(notification.body.htmlContent.includes("&lt;img"));
});

test("subscribe tolerates non-object bodies", async () => {
  for (const body of [null, undefined, 5, [], "not json", "null", true]) {
    const res = await subscribe(body);
    assert.equal(res.statusCode, 400);
  }
});

// --- rate limit (Redis REST mock) ---
function installRedisMock({ down = false, hang = false } = {}) {
  const counts = new Map();
  const ttls = new Map();
  const commands = [];
  const realFetch = global.fetch;
  global.fetch = async (url, options = {}) => {
    if (url !== "https://kv.example.test") return realFetch(url, options);
    if (down) throw new Error("connect refused");
    if (hang) return new Promise(() => {});
    const [cmd, key, ...args] = JSON.parse(options.body);
    commands.push([cmd, key]);
    let result = null;
    if (cmd === "SET") { if (!counts.has(key)) { counts.set(key, 0); ttls.set(key, args[2]); result = "OK"; } }
    if (cmd === "INCR") { counts.set(key, (counts.get(key) || 0) + 1); result = counts.get(key); }
    if (cmd === "TTL") result = ttls.get(key) ?? -1;
    return { ok: true, status: 200, json: async () => ({ result }) };
  };
  process.env.KV_REST_API_URL = "https://kv.example.test";
  process.env.KV_REST_API_TOKEN = "kv-token";
  return {
    counts, commands,
    restore() {
      global.fetch = realFetch;
      delete process.env.KV_REST_API_URL;
      delete process.env.KV_REST_API_TOKEN;
    },
  };
}

async function subscribeFrom(ip, email) {
  brevoCalls.length = 0;
  const res = response();
  await subscribeHandler({ method: "POST", headers: { "x-forwarded-for": ip }, body: { email } }, res);
  return res;
}

test("subscribe rate limits one email after 3 attempts with Retry-After", async () => {
  const redis = installRedisMock();
  try {
    for (let i = 0; i < 3; i++) assert.equal((await subscribeFrom("1.2.3.4", "a@example.test")).statusCode, 200);
    const res = await subscribeFrom("1.2.3.4", "a@example.test");
    assert.equal(res.statusCode, 429);
    assert.equal(res.headers["Retry-After"], "3600");
    assert.equal(brevoCalls.length, 0);
    assert.equal((await subscribeFrom("1.2.3.5", "b@example.test")).statusCode, 200);
  } finally { redis.restore(); }
});

test("subscribe rate limits one IP after 10 attempts across emails", async () => {
  const redis = installRedisMock();
  try {
    for (let i = 0; i < 10; i++) assert.equal((await subscribeFrom("9.9.9.9", `u${i}@example.test`)).statusCode, 200);
    assert.equal((await subscribeFrom("9.9.9.9", "u99@example.test")).statusCode, 429);
    assert.equal((await subscribeFrom("8.8.8.8", "u99@example.test")).statusCode, 200);
  } finally { redis.restore(); }
});

test("subscribe rate limit keys never contain raw IPs or emails", async () => {
  const redis = installRedisMock();
  try {
    await subscribeFrom("7.7.7.7", "secret@example.test");
    assert.ok(redis.commands.length > 0);
    for (const [, key] of redis.commands) {
      assert.equal(key.includes("7.7.7.7"), false);
      assert.equal(key.includes("secret"), false);
    }
  } finally { redis.restore(); }
});

test("subscribe fails open when the rate limit store is down or unconfigured", async () => {
  const redis = installRedisMock({ down: true });
  try {
    assert.equal((await subscribeFrom("1.1.1.1", "down@example.test")).statusCode, 200);
  } finally { redis.restore(); }
  assert.equal((await subscribeFrom("1.1.1.1", "unconfigured@example.test")).statusCode, 200);
});

test("blocked requests do not consume the global signup budget", async () => {
  const redis = installRedisMock();
  try {
    for (let i = 0; i < 30; i++) await subscribeFrom("6.6.6.6", `spam${i}@example.test`);
    assert.equal(redis.counts.get("subscribe:rate:global"), 10);
  } finally { redis.restore(); }
});

test("IPv6 clients are limited per /64 prefix", async () => {
  const redis = installRedisMock();
  try {
    for (let i = 0; i < 10; i++) assert.equal((await subscribeFrom(`2001:db8:1:2::${i + 1}`, `v6${i}@example.test`)).statusCode, 200);
    assert.equal((await subscribeFrom("2001:0db8:0001:0002:ffff::9", "v6x@example.test")).statusCode, 429);
    assert.equal((await subscribeFrom("2001:db8:1:3::1", "v6y@example.test")).statusCode, 200);
  } finally { redis.restore(); }
});

test("subscribe fails open when the rate limit store hangs", async () => {
  const redis = installRedisMock({ hang: true });
  try {
    const started = Date.now();
    assert.equal((await subscribeFrom("3.3.3.3", "slow@example.test")).statusCode, 200);
    assert.ok(Date.now() - started < 4000);
  } finally { redis.restore(); }
});

test("invalid emails are rejected before touching the rate limit store", async () => {
  const redis = installRedisMock();
  try {
    assert.equal((await subscribeFrom("2.2.2.2", "nope")).statusCode, 400);
    assert.equal(redis.commands.length, 0);
  } finally { redis.restore(); }
});
