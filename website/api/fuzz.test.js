import assert from "node:assert/strict";
import test from "node:test";

import feedbackHandler from "./feedback.js";
import subscribeHandler from "./subscribe.js";
import downloadHandler from "./download.js";
import statsHandler from "./download-stats.js";
import agentListHandler from "./agent/feedback/index.js";
import agentDetailHandler from "./agent/feedback/[id].js";

const SEED = Number(process.env.FUZZ_SEED || 20261209);
const FEEDBACK_TOKEN = "fuzz-feedback-token";
const ROUNDS = Number(process.env.FUZZ_ROUNDS || 400);

function mulberry32(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

const rand = mulberry32(SEED);
const pick = (items) => items[Math.floor(rand() * items.length)];
const int = (max) => Math.floor(rand() * max);

function queryValue() {
  const kind = int(4);
  if (kind === 0) return undefined;
  if (kind === 1) return [pick(NASTY_STRINGS), pick(NASTY_STRINGS)];
  return pick([...NASTY_STRINGS, "1", "0", "30", "366", "367", "-5", "1.5", "1e3", "new", "resolved"]);
}

const NASTY_STRINGS = [
  "", " ", "\u0000", "\n", "\r\n", "‮", "\ud800", "a".repeat(300), "a".repeat(20_000),
  "__proto__", "constructor", "toString", "../../etc/passwd", "<script>alert(1)</script>",
  "a@b.c", "a@b", "@", "a@@b.c", "é".repeat(200), "é".repeat(200), "%00", "null", "true", "NaN",
  "00000000-0000-4000-8000-000000000000", "dGVzdA==", "dGVzdA", "====", "😀".repeat(100),
];

function randomValue(depth = 0) {
  const kind = int(depth > 2 ? 6 : 9);
  if (kind === 0) return null;
  if (kind === 1) return rand() < 0.5;
  if (kind === 2) return pick([0, -1, 1.5, NaN, Infinity, 2 ** 53, -(2 ** 31), 1e308]);
  if (kind === 3 || kind === 4 || kind === 5) return pick(NASTY_STRINGS);
  if (kind === 6) return Array.from({ length: int(4) }, () => randomValue(depth + 1));
  return Object.fromEntries(Array.from({ length: int(5) }, () => [
    pick(["message", "email", "token", "status", "labels", "x", "__proto__", "constructor"]),
    randomValue(depth + 1),
  ]));
}

function randomBody() {
  const kind = int(6);
  if (kind === 0) return randomValue();
  if (kind === 1) return JSON.stringify(randomValue());
  if (kind === 2) return Buffer.from(pick(NASTY_STRINGS));
  if (kind === 3) return pick(["{", "[", "{\"a\":", "\u0000", "{\"__proto__\":{\"x\":1}}", "[[[[[[[[[[[[[[[[[[[[[[["]);
  const valid = {
    token: FEEDBACK_TOKEN,
    message: "hello",
    appVersion: "1.0",
    macOSVersion: "15.0",
    installId: "00000000-0000-4000-8000-000000000000",
  };
  const mutated = Object.fromEntries([
    ...Object.entries(valid),
    ...Array.from({ length: 1 + int(3) }, () => [pick([...Object.keys(valid), "email", "diagnosticsBase64"]), randomValue()]),
  ]);
  return kind === 4 ? mutated : JSON.stringify(mutated);
}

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

global.fetch = async (url, options = {}) => {
  if (String(url).startsWith("https://api.github.com")) return { ok: false, status: 500, json: async () => ({}) };
  const command = options.body ? JSON.parse(options.body) : [];
  const answer = Array.isArray(command[0]) ? command.map(() => ({ result: "OK" })) : { result: pick([null, 1, 6, [], "OK"]) };
  return { ok: true, status: 200, json: async () => answer };
};

console.error = () => {};
console.info = () => {};
process.env.KV_REST_API_URL = "https://kv.example.test";
process.env.KV_REST_API_TOKEN = "kv-token";
process.env.BREVO_API_KEY = "brevo-key";
process.env.BREVO_SENDER_EMAIL = "sender@example.test";
process.env.FEEDBACK_SHARED_TOKEN = FEEDBACK_TOKEN;
process.env.FEEDBACK_AGENT_TOKEN = "agent-token";
process.env.DOWNLOAD_STATS_TOKEN = "stats-token";

const ALLOWED_STATUS = new Set([200, 202, 204, 302, 400, 401, 404, 405, 409, 413, 429, 502, 503]);

async function exercise(label, handler, makeRequest) {
  const seen = new Set();
  for (let i = 0; i < ROUNDS; i++) {
    const req = makeRequest();
    const res = response();
    const started = Date.now();
    try {
      await handler(req, res);
    } catch (error) {
      assert.fail(`${label} threw on seed ${SEED} round ${i}: ${error.stack}\nrequest: ${JSON.stringify(req)}`);
    }
    assert.ok(Date.now() - started < 500, `${label} took too long on round ${i}`);
    assert.ok(ALLOWED_STATUS.has(res.statusCode), `${label} returned ${res.statusCode} on round ${i}`);
    seen.add(res.statusCode);
  }
  return seen;
}

test("feedback handler survives random bodies", async () => {
  const seen = await exercise("feedback", feedbackHandler, () => ({ method: "POST", headers: { "x-forwarded-for": pick(NASTY_STRINGS) }, body: randomBody() }));
  // Without these the fuzzing could stop at the token check and still pass.
  for (const status of [202, 400, 401]) assert.ok(seen.has(status), `no request reached a ${status}`);
});

test("subscribe handler survives random bodies", async () => {
  await exercise("subscribe", subscribeHandler, () => ({ method: "POST", headers: { origin: pick(NASTY_STRINGS) }, body: randomBody() }));
});

test("download handler survives random query and headers", async () => {
  await exercise("download", downloadHandler, () => ({
    method: pick(["GET", "HEAD", "POST"]),
    query: { src: queryValue(), v: queryValue(), b: queryValue() },
    headers: { "user-agent": pick(NASTY_STRINGS), referer: pick(NASTY_STRINGS) },
  }));
});

test("download stats handler survives random query", async () => {
  await exercise("stats", statsHandler, () => ({
    method: "GET",
    query: { days: queryValue() },
    headers: { authorization: pick(["Bearer stats-token", "Bearer x", undefined]) },
  }));
});

test("agent list and detail handlers survive random input", async () => {
  await exercise("agent-list", agentListHandler, () => ({
    method: "GET",
    query: { cursor: queryValue(), limit: queryValue(), status: queryValue() },
    headers: { authorization: "Bearer agent-token" },
  }));
  await exercise("agent-detail", agentDetailHandler, () => ({
    method: pick(["GET", "PATCH"]),
    query: { id: pick(["00000000-0000-4000-8000-000000000000", ...NASTY_STRINGS]) },
    headers: { authorization: "Bearer agent-token" },
    body: randomBody(),
  }));
});
