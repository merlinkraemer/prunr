// Deterministic edge-case regressions found while fuzzing the API handlers.
import assert from "node:assert/strict";
import test from "node:test";

import feedbackHandler from "./feedback.js";
import subscribeHandler from "./subscribe.js";
import downloadHandler from "./download.js";
import statsHandler from "./download-stats.js";
import agentListHandler from "./agent/feedback/index.js";
import agentDetailHandler from "./agent/feedback/[id].js";
import { downloadStats } from "./download-store.js";

const ENV_KEYS = ["KV_REST_API_URL", "KV_REST_API_TOKEN", "BREVO_API_KEY", "BREVO_SENDER_EMAIL", "FEEDBACK_AGENT_TOKEN", "DOWNLOAD_STATS_TOKEN", "FEEDBACK_SHARED_TOKEN"];
const UUID = "00000000-0000-4000-8000-000000000000";

console.error = () => {};
console.info = () => {};

let kvResult = () => null;
const sent = [];
global.fetch = async (url, options = {}) => {
  if (String(url).startsWith("https://api.github.com")) return { ok: false, status: 500, json: async () => ({}) };
  if (String(url).includes("brevo")) {
    sent.push(JSON.parse(options.body));
    return { ok: true, status: 201, json: async () => ({}) };
  }
  const command = JSON.parse(options.body);
  const result = Array.isArray(command[0]) ? command.map(() => ({ result: "OK" })) : { result: kvResult(command) };
  return { ok: true, status: 200, json: async () => result };
};

function setEnv(values = {}) {
  for (const key of ENV_KEYS) delete process.env[key];
  Object.assign(process.env, values);
}

function response() {
  return {
    headers: {}, statusCode: null, body: null,
    setHeader(name, value) { this.headers[name] = value; },
    status(code) { this.statusCode = code; return this; },
    json(body) { this.body = body; return this; },
    end() { return this; },
  };
}

async function call(handler, req) {
  const res = response();
  await handler({ headers: {}, query: {}, ...req }, res);
  return res;
}

const validFeedback = { token: "prunr-alpha-feedback-v1", message: "hi", appVersion: "1", macOSVersion: "15", installId: UUID };
const feedbackEnv = { FEEDBACK_SHARED_TOKEN: validFeedback.token, KV_REST_API_URL: "https://kv.test", KV_REST_API_TOKEN: "t", BREVO_API_KEY: "k", BREVO_SENDER_EMAIL: "s@x.test" };

test("every handler rejects unsupported methods with 405 and an Allow header", async () => {
  setEnv({ FEEDBACK_AGENT_TOKEN: "a", DOWNLOAD_STATS_TOKEN: "s" });
  const cases = [
    [feedbackHandler, "GET"], [feedbackHandler, "PUT"], [subscribeHandler, "GET"], [subscribeHandler, "DELETE"],
    [downloadHandler, "POST"], [statsHandler, "POST"], [agentListHandler, "POST"], [agentDetailHandler, "DELETE"],
  ];
  for (const [handler, method] of cases) {
    const res = await call(handler, { method });
    assert.equal(res.statusCode, 405, method);
    assert.ok(res.headers.Allow);
  }
});

test("handlers fail closed when environment is missing", async () => {
  setEnv();
  assert.equal((await call(statsHandler, { method: "GET" })).statusCode, 503);
  assert.equal((await call(agentListHandler, { method: "GET" })).statusCode, 503);
  assert.equal((await call(agentDetailHandler, { method: "GET", query: { id: UUID } })).statusCode, 503);
  assert.equal((await call(subscribeHandler, { method: "POST", body: { email: "a@b.co" } })).statusCode, 500);
  assert.equal((await call(feedbackHandler, { method: "POST", body: validFeedback })).statusCode, 503);
  assert.equal((await call(downloadHandler, { method: "GET" })).statusCode, 302);
  setEnv({ FEEDBACK_SHARED_TOKEN: validFeedback.token });
  assert.equal((await call(feedbackHandler, { method: "POST", body: validFeedback })).statusCode, 500);
});

test("an empty bearer token never authenticates", async () => {
  setEnv({ FEEDBACK_AGENT_TOKEN: "", DOWNLOAD_STATS_TOKEN: "" });
  for (const authorization of ["Bearer ", "Bearer", ""]) {
    assert.equal((await call(statsHandler, { method: "GET", headers: { authorization } })).statusCode, 503);
  }
});

test("oversized feedback bodies are refused in every encoding", async () => {
  setEnv(feedbackEnv);
  const huge = "x".repeat(400 * 1024);
  for (const body of [huge, Buffer.from(huge), { ...validFeedback, message: huge }]) {
    assert.equal((await call(feedbackHandler, { method: "POST", body })).statusCode, 413);
  }
});

test("feedback handles malformed json, wrong content shapes and unicode", async () => {
  setEnv(feedbackEnv);
  kvResult = () => 1;
  for (const body of ["{", "[]", "null", "\"str\"", "7", Buffer.from([0xff, 0xfe, 0x00]), undefined, null]) {
    assert.equal((await call(feedbackHandler, { method: "POST", body })).statusCode, 400, String(body));
  }
  const ok = await call(feedbackHandler, { method: "POST", body: JSON.stringify({ ...validFeedback, message: "Grüße 😀 ‮ <b>" }) });
  assert.equal(ok.statusCode, 202);
});

test("feedback rejects crlf in the reply-to email before any mail is sent", async () => {
  setEnv(feedbackEnv);
  kvResult = () => 1;
  sent.length = 0;
  const res = await call(feedbackHandler, { method: "POST", body: { ...validFeedback, email: "a@b.co\r\nBcc: evil@x.test" } });
  assert.equal(res.statusCode, 400);
  assert.equal(sent.length, 0);
});

test("subscribe never reflects a hostile origin and rejects crlf emails", async () => {
  setEnv({ BREVO_API_KEY: "k", BREVO_SENDER_EMAIL: "s@x.test" });
  const res = await call(subscribeHandler, { method: "POST", headers: { origin: "https://evil.test\r\nX: y" }, body: { email: "a@b.co" } });
  assert.equal(res.headers["Access-Control-Allow-Origin"], "https://merlinkraemer.github.io");
  for (const body of [{ email: { toString: 5 } }, { email: "a@b.co\r\nBcc: x@y.z" }, { email: "__proto__" }]) {
    assert.equal((await call(subscribeHandler, { method: "POST", body })).statusCode, 400);
  }
});

test("agent detail rejects ids that are not uuids, and prototype-key patches", async () => {
  setEnv({ FEEDBACK_AGENT_TOKEN: "a", KV_REST_API_URL: "https://kv.test", KV_REST_API_TOKEN: "t" });
  const headers = { authorization: "Bearer a" };
  for (const id of ["-".repeat(36), "a".repeat(36), `${UUID}\n`, ["x", UUID]]) {
    assert.equal((await call(agentDetailHandler, { method: "GET", headers, query: { id } })).statusCode, 400, String(id));
  }
  for (const body of ['{"__proto__":{"status":"resolved"}}', '{"constructor":{"status":"resolved"}}', '{"labels":["__proto__"],"status":"bogus"}']) {
    assert.equal((await call(agentDetailHandler, { method: "PATCH", headers, query: { id: UUID }, body })).statusCode, 400);
  }
  assert.equal(({}).status, undefined);
});

test("agent list rejects hostile paging and status values", async () => {
  setEnv({ FEEDBACK_AGENT_TOKEN: "a", KV_REST_API_URL: "https://kv.test", KV_REST_API_TOKEN: "t" });
  const headers = { authorization: "Bearer a" };
  for (const query of [{ limit: "0" }, { limit: "101" }, { limit: "-1" }, { limit: "1e1000" }, { cursor: "NaN" }, { cursor: "10001" }, { status: "__proto__" }, { status: ["new", "new"] }]) {
    assert.equal((await call(agentListHandler, { method: "GET", headers, query })).statusCode, 400, JSON.stringify(query));
  }
});

test("download tolerates hostile query and header values without throwing", async () => {
  setEnv();
  for (const query of [{ src: ["a", "b"] }, { src: "\u0000" }, { v: "1.2.3", b: "1\n" }, { v: ["1.0"], b: ["1"] }, { src: "x".repeat(10_000) }]) {
    const res = await call(downloadHandler, { method: "GET", query, headers: { referer: "http://[::1", "user-agent": "\u0000" } });
    assert.equal(res.statusCode, 302);
    assert.ok(res.headers.Location.startsWith("https://github.com/"));
  }
});

test("download stats never write stored field names onto Object.prototype", async () => {
  setEnv({ KV_REST_API_URL: "https://kv.test", KV_REST_API_TOKEN: "t" });
  kvResult = ([name]) => name === "GET" ? "3"
    : name === "ZREVRANGE" ? ["2026-01-01"]
      : ["total", "3", "src:__proto__", "2", "src:constructor", "1", "__proto__:polluted", "9", "constructor:x", "1", "nocolon", "4", "src:", "1"];
  const stats = await downloadStats({ days: 5 });
  assert.equal(({}).polluted, undefined);
  assert.equal(Object.getPrototypeOf(stats.src), Object.prototype);
  assert.equal(Object.hasOwn(stats.src, "__proto__"), true);
  assert.equal(stats.src.constructor, 1);
  assert.equal(JSON.parse(JSON.stringify(stats)).byDay[0].src.constructor, 1);
});

test("download stats survive non-string and malformed counter rows", async () => {
  setEnv({ KV_REST_API_URL: "https://kv.test", KV_REST_API_TOKEN: "t" });
  kvResult = ([name]) => name === "GET" ? "7" : name === "ZREVRANGE" ? ["d1", "d2"] : [null, undefined, 5, "7", "ua:mac"];
  const stats = await downloadStats({ days: 5 });
  assert.equal(stats.days, 2);
  assert.ok(Number.isFinite(stats.total));
});
