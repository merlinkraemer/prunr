import assert from "node:assert/strict";
import test from "node:test";

import feedbackHandler from "./feedback.js";
import agentListHandler from "./agent/feedback/index.js";
import agentDetailHandler from "./agent/feedback/[id].js";
import { listFeedback } from "./feedback-store.js";

const store = new Map();
const ttls = new Map();
const sortedIds = [];
const receivedAt = new Map();
const withoutTimeLimit = new Set();
let afterGet = null;
const sentEmails = [];
let brevoShouldFail = false;

function jsonResponse(result, status = 200) {
  return { ok: status >= 200 && status < 300, status, json: async () => ({ result }) };
}

function installFetchMock() {
  global.fetch = async (url, options = {}) => {
    if (!(options.signal instanceof AbortSignal)) withoutTimeLimit.add(url);
    if (url === "https://api.brevo.com/v3/smtp/email") {
      sentEmails.push(JSON.parse(options.body));
      return { ok: !brevoShouldFail, status: brevoShouldFail ? 503 : 201, json: async () => ({}) };
    }

    if (url === "https://kv.example.test/multi-exec") {
      const commands = JSON.parse(options.body);
      for (const [command, ...args] of commands) {
        if (command === "SET") store.set(args[0], args[1]);
        if (command === "ZADD" && !sortedIds.includes(args[2])) sortedIds.push(args[2]);
        if (command === "ZADD") receivedAt.set(args[2], args[1]);
        if (command === "ZREMRANGEBYSCORE") {
          const old = sortedIds.filter((id) => receivedAt.get(id) >= args[1] && receivedAt.get(id) <= args[2]);
          for (const id of old) sortedIds.splice(sortedIds.indexOf(id), 1);
        }
      }
      return { ok: true, status: 200, json: async () => commands.map(() => ({ result: "OK" })) };
    }

    assert.equal(url, "https://kv.example.test");
    const [command, ...args] = JSON.parse(options.body);
    if (command === "SET") {
      if (args.includes("NX") && store.has(args[0])) return jsonResponse(null);
      if (args.includes("XX") && !store.has(args[0])) return jsonResponse(null);
      store.set(args[0], args[1]);
      if (args.includes("EX")) ttls.set(args[0], args[args.indexOf("EX") + 1]);
      return jsonResponse("OK");
    }
    if (command === "TTL") return jsonResponse(ttls.get(args[0]) ?? -1);
    if (command === "GET") {
      const value = store.get(args[0]) ?? null;
      afterGet?.(args[0]);
      return jsonResponse(value);
    }
    if (command === "INCR") {
      const value = Number(store.get(args[0]) || 0) + 1;
      store.set(args[0], String(value));
      return jsonResponse(value);
    }
    if (command === "EXPIRE") {
      ttls.set(args[0], args[1]);
      return jsonResponse(1);
    }
    if (command === "ZREMRANGEBYRANK") return jsonResponse(1);
    if (command === "ZADD") {
      if (!sortedIds.includes(args[2])) sortedIds.push(args[2]);
      return jsonResponse(1);
    }
    if (command === "ZREVRANGE") {
      const [start, end] = args.slice(1).map(Number);
      return jsonResponse([...sortedIds].reverse().slice(start, end + 1));
    }
    if (command === "ZCARD") return jsonResponse(sortedIds.length);
    if (command === "EVAL") {
      const [, , key, notificationStatus, updatedAt] = args;
      const record = JSON.parse(store.get(key));
      record.notificationStatus = notificationStatus;
      record.updatedAt = updatedAt;
      store.set(key, JSON.stringify(record));
      return jsonResponse(1);
    }
    throw new Error(`Unhandled Redis command: ${command}`);
  };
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

function feedbackRequest(overrides = {}) {
  return {
    method: "POST",
    headers: { "x-forwarded-for": "203.0.113.1" },
    body: {
      token: "public-token",
      message: "The scan feels slow after waking my Mac.",
      email: "tester@example.com",
      appVersion: "0.11.0",
      macOSVersion: "26.0",
      installId: "d2719a21-b42d-4e4e-9c96-58fbe0ab0ea1",
      diagnosticsBase64: Buffer.from("redacted diagnostic log").toString("base64"),
      ...overrides,
    },
  };
}

process.env.KV_REST_API_URL = "https://kv.example.test";
process.env.KV_REST_API_TOKEN = "kv-token";
process.env.FEEDBACK_SHARED_TOKEN = "public-token";
process.env.FEEDBACK_AGENT_TOKEN = "agent-token";
process.env.BREVO_API_KEY = "brevo-key";
process.env.BREVO_SENDER_EMAIL = "feedback@prunr.app";
installFetchMock();

test("feedback is persisted, emailed, and agent-triageable", async () => {
  const submitResponse = response();
  await feedbackHandler(feedbackRequest(), submitResponse);

  assert.equal(submitResponse.statusCode, 202);
  assert.equal(typeof submitResponse.body.id, "string");
  assert.equal(sentEmails.length, 1);

  const listResponse = response();
  await agentListHandler({
    method: "GET",
    headers: { authorization: "Bearer agent-token" },
    query: { status: "new" },
  }, listResponse);
  assert.equal(listResponse.statusCode, 200);
  assert.equal(listResponse.body.feedback.length, 1);
  assert.equal(listResponse.body.feedback[0].hasDiagnostics, true);
  assert.equal(Object.hasOwn(listResponse.body.feedback[0], "diagnosticsBase64"), false);

  const detailResponse = response();
  await agentDetailHandler({
    method: "GET",
    headers: { authorization: "Bearer agent-token" },
    query: { id: submitResponse.body.id },
  }, detailResponse);
  assert.equal(detailResponse.statusCode, 200);
  assert.equal(detailResponse.body.feedback.diagnosticsBase64, Buffer.from("redacted diagnostic log").toString("base64"));

  const patchResponse = response();
  await agentDetailHandler({
    method: "PATCH",
    headers: { authorization: "Bearer agent-token" },
    query: { id: submitResponse.body.id },
    body: { status: "in_progress", labels: ["scan", "performance"], agentSummary: "Reproduce after wake." },
  }, patchResponse);
  assert.equal(patchResponse.statusCode, 200);
  assert.deepEqual(patchResponse.body.feedback.labels, ["scan", "performance"]);
  assert.equal(patchResponse.body.feedback.status, "in_progress");
});

test("feedback rejects a wrong token and a missing token", async () => {
  const wrong = response();
  await feedbackHandler(feedbackRequest({ token: "wrong-token" }), wrong);
  assert.equal(wrong.statusCode, 401);

  const absent = response();
  await feedbackHandler(feedbackRequest({ token: undefined }), absent);
  assert.equal(absent.statusCode, 401);

  const prefix = response();
  await feedbackHandler(feedbackRequest({ token: "public-token-extra" }), prefix);
  assert.equal(prefix.statusCode, 401);
});

test("feedback fails closed when FEEDBACK_SHARED_TOKEN is unset, even for the old default", async () => {
  const saved = process.env.FEEDBACK_SHARED_TOKEN;
  const errors = [];
  const originalError = console.error;
  console.error = (...args) => errors.push(args.join(" "));
  try {
    for (const envValue of [undefined, ""]) {
      if (envValue === undefined) delete process.env.FEEDBACK_SHARED_TOKEN;
      else process.env.FEEDBACK_SHARED_TOKEN = envValue;
      for (const token of ["prunr-alpha-feedback-v1", undefined, ""]) {
        const res = response();
        await feedbackHandler(feedbackRequest({ token }), res);
        assert.equal(res.statusCode, 503);
      }
      for (const token of [["public-token"], 42, {}]) {
        const res = response();
        await feedbackHandler(feedbackRequest({ token }), res);
        assert.equal(res.statusCode, 503);
      }
    }
  } finally {
    console.error = originalError;
    process.env.FEEDBACK_SHARED_TOKEN = saved;
  }
  for (const token of [["public-token"], 42, {}]) {
    const res = response();
    await feedbackHandler(feedbackRequest({ token }), res);
    assert.equal(res.statusCode, 401);
  }
  assert.match(errors[0], /FEEDBACK_SHARED_TOKEN/);
});

test("agent endpoints require a separate bearer token", async () => {
  const res = response();
  await agentListHandler({ method: "GET", headers: {}, query: {} }, res);
  assert.equal(res.statusCode, 401);
  assert.equal(res.headers["WWW-Authenticate"], "Bearer");
});

test("a noisy installation is rate limited before another email is sent", async () => {
  const installId = "1278aa21-b42d-4e4e-9c96-58fbe0ab0ea1";
  for (let index = 0; index < 5; index += 1) {
    const res = response();
    await feedbackHandler(feedbackRequest({ installId, message: `Message ${index}` }), res);
    assert.equal(res.statusCode, 202);
  }
  const res = response();
  await feedbackHandler(feedbackRequest({ installId, message: "Too many" }), res);
  assert.equal(res.statusCode, 429);
});

// --- rate limit ---
const uuid = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, "0")}`;
const rateKeys = () => [...store.keys()].filter((key) => key.startsWith("feedback:rate:"));

function resetStore() {
  store.clear();
  ttls.clear();
  sortedIds.length = 0;
  sentEmails.length = 0;
}

// The short windows end, the daily ones keep running.
function passShortWindows() {
  for (const key of rateKeys()) {
    if (ttls.get(key) < 24 * 60 * 60) { store.delete(key); ttls.delete(key); }
  }
}

async function submitFrom(ip, installId) {
  const res = response();
  await feedbackHandler({ ...feedbackRequest({ installId }), headers: { "x-forwarded-for": ip } }, res);
  return res;
}

test("one sender's refused requests do not switch off feedback for everyone", async () => {
  resetStore();
  let accepted = 0;
  for (let n = 0; n < 200; n += 1) accepted += (await submitFrom("198.51.100.1", uuid(n))).statusCode === 202;
  assert.equal(accepted, 10);
  assert.equal(sentEmails.length, 10);
  assert.equal((await submitFrom("198.51.100.2", uuid(999))).statusCode, 202);
});

test("one sender cannot use up the shared daily limit by waiting out the short window", async () => {
  resetStore();
  let accepted = 0;
  for (let n = 0; n < 960; n += 1) {
    if (n % 10 === 0) passShortWindows();
    accepted += (await submitFrom("198.51.100.1", uuid(n))).statusCode === 202;
  }
  assert.equal(accepted, 40);
  passShortWindows();
  assert.equal((await submitFrom("198.51.100.2", uuid(9999))).statusCode, 202);
});

test("a refused installation does not use up the limit of its shared address", async () => {
  resetStore();
  for (let n = 0; n < 50; n += 1) await submitFrom("198.51.100.3", uuid(1));
  assert.equal((await submitFrom("198.51.100.3", uuid(2))).statusCode, 202);
});

test("the shared daily limit refuses with Retry-After and is logged", async () => {
  resetStore();
  store.set("feedback:rate:global", "200");
  ttls.set("feedback:rate:global", 3_600);
  const errors = [];
  const originalError = console.error;
  console.error = (...args) => errors.push(args.join(" "));
  let res;
  try { res = await submitFrom("198.51.100.4", uuid(1)); } finally { console.error = originalError; }
  assert.equal(res.statusCode, 429);
  assert.equal(res.headers["Retry-After"], "3600");
  assert.ok(errors.some((line) => line.includes("feedback:rate:global")));
});

test("no rate limit counter can outlive its window", async () => {
  resetStore();
  await submitFrom("198.51.100.5", uuid(1));
  assert.ok(rateKeys().length >= 3);
  for (const key of rateKeys()) assert.ok(ttls.get(key) > 0, `${key} never expires`);

  // Left behind without an expiry by the old code: the next refusal repairs it.
  store.set("feedback:rate:global", "5000");
  ttls.delete("feedback:rate:global");
  assert.equal((await submitFrom("198.51.100.6", uuid(2))).statusCode, 429);
  assert.equal(ttls.get("feedback:rate:global"), 24 * 60 * 60);
});

test("feedback limits hold no raw address and count an IPv6 /64 as one sender", async () => {
  resetStore();
  for (let n = 0; n < 10; n += 1) assert.equal((await submitFrom(`2001:db8:1:2::${n + 1}`, uuid(n))).statusCode, 202);
  assert.equal((await submitFrom("2001:db8:1:2:ffff::9", uuid(50))).statusCode, 429);
  assert.equal((await submitFrom("2001:db8:1:3::1", uuid(51))).statusCode, 202);
  for (const key of rateKeys()) assert.equal(key.includes("2001"), false, key);
});

test("IPv4 senders written as IPv6 do not share one limit", async () => {
  resetStore();
  for (let n = 0; n < 11; n += 1) await submitFrom("::ffff:203.0.113.7", uuid(n));
  assert.equal((await submitFrom("::ffff:203.0.113.8", uuid(50))).statusCode, 202);
  assert.equal((await submitFrom("203.0.113.7", uuid(51))).statusCode, 429);
});

test("a Brevo outage does not make an already-persisted submission retry", async () => {
  brevoShouldFail = true;
  const res = response();
  await feedbackHandler(feedbackRequest({
    installId: "2278aa21-b42d-4e4e-9c96-58fbe0ab0ea1",
    message: "Store this even if email is down.",
  }), res);
  brevoShouldFail = false;

  assert.equal(res.statusCode, 202);
  const detailResponse = response();
  await agentDetailHandler({
    method: "GET",
    headers: { authorization: "Bearer agent-token" },
    query: { id: res.body.id },
  }, detailResponse);
  assert.equal(detailResponse.body.feedback.notificationStatus, "failed");
});

test("no call to the store or Brevo can hang a submission", async () => {
  resetStore();
  withoutTimeLimit.clear();
  assert.equal((await submitFrom("198.51.100.20", uuid(1))).statusCode, 202);
  assert.deepEqual([...withoutTimeLimit], []);
});

test("triage does not bring back a record that expires meanwhile", async () => {
  resetStore();
  const { body } = await submitFrom("198.51.100.21", uuid(1));
  afterGet = (key) => store.delete(key);
  const res = response();
  try {
    await agentDetailHandler({
      method: "PATCH",
      headers: { authorization: "Bearer agent-token" },
      query: { id: body.id },
      body: { status: "resolved" },
    }, res);
  } finally { afterGet = null; }
  assert.equal(res.statusCode, 404);
  assert.equal(store.has(`feedback:${body.id}`), false);
});

test("ids of records older than 90 days leave the list", async () => {
  resetStore();
  const day = 24 * 60 * 60 * 1000;
  for (const [id, age] of [[uuid(70), 91], [uuid(71), 89]]) {
    sortedIds.push(id);
    receivedAt.set(id, Date.now() - age * day);
  }
  const { body } = await submitFrom("198.51.100.22", uuid(1));
  assert.deepEqual(sortedIds, [uuid(71), body.id]);
});

test("filtered pagination preserves matches from a partially matching chunk", async () => {
  store.clear();
  sortedIds.length = 0;
  for (let index = 0; index < 50; index += 1) {
    const id = `00000000-0000-4000-8000-${String(index).padStart(12, "0")}`;
    const status = index >= 30 || index < 25 ? "new" : "resolved";
    store.set(`feedback:${id}`, JSON.stringify({ id, status, labels: [], diagnosticsBase64: null }));
    sortedIds.push(id);
  }

  const firstPage = await listFeedback({ limit: 25, status: "new" });
  assert.equal(firstPage.feedback.length, 25);
  assert.equal(firstPage.nextCursor, 30);

  const secondPage = await listFeedback({ cursor: firstPage.nextCursor, limit: 25, status: "new" });
  assert.equal(secondPage.feedback.length, 20);
  assert.equal(secondPage.nextCursor, null);
});
