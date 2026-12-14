// Issue #333: each tick logs one kvwrites line, the successful KV puts and deletes by key class.
import { test } from "node:test";
import assert from "node:assert/strict";
import { fakeKV, pkcs8Pem, GH, NOW } from "./fakes.js";
import { worldFor, setupFor, st, keyOf } from "./pool-world.js";
import { PERIOD_MS } from "../src/index.js";
import { POOLS } from "../src/pools.js";

const NOS = POOLS.nos;
const MAC = POOLS.swmMacos;
const LIVE_TOKEN = "ghs_live_installation_token_value";
const quietRepos = Object.fromEntries(["r0", "r1", "r2"].map((r) => [r, []]));
const mintKey = (pool) =>
  `POST ${GH}/app/installations/${pool === NOS ? 77 : 88}/access_tokens`;

let pems;
async function keys() {
  pems ??= { nos: (await pkcs8Pem()).pem, swm: (await pkcs8Pem()).pem };
  return { APP_KEY_PKCS8: pems.nos, SWM_APP_KEY_PKCS8: pems.swm };
}

// Runs one quiet tick on the store and returns the parsed kvwrites line and every log line.
async function run(t, pool, store, tickNo = 0) {
  const lines = [];
  t.mock.method(console, "log", (m) => lines.push(String(m)));
  const now = NOW + tickNo * PERIOD_MS;
  const routes = worldFor(pool, {
    repos: quietRepos,
    now,
    extra: { [mintKey(pool)]: { status: 201, json: { token: LIVE_TOKEN } } },
  });
  const s = setupFor(pool, routes, {}, await keys(), store);
  let error = null;
  try {
    await s.tick(now);
  } catch (e) {
    error = e;
  }
  const hits = lines.filter((l) => l.startsWith("kvwrites "));
  assert.equal(hits.length, 1);
  return { o: JSON.parse(hits[0].slice(9)), lines, error };
}

for (const pool of [NOS, MAC]) {
  test(`${pool.id}: a minting first tick counts a token put and a state put`, async (t) => {
    const { o } = await run(t, pool, fakeKV());
    assert.equal(o.pool, pool.id);
    assert.equal(o.puts.token, 1);
    assert.equal(o.puts.state, 1);
    // The macOS pool also saves its lost-runner cursor.
    assert.equal(o.puts.lostChecked, pool.rerunLost ? 1 : 0);
    assert.equal(o.putTotal, pool.rerunLost ? 3 : 2);
    assert.equal(o.deleteTotal, 0);
    assert.equal(o.puts.skips + o.puts.drill + o.puts.other, 0);
  });

  test(`${pool.id}: a quiet tick logs zeros, not nothing`, async (t) => {
    const store = fakeKV({
      [keyOf(pool, "token")]: "cached",
      [keyOf(pool, "state")]: st(pool, { goods: 2, cursor: 0 }),
    });
    await run(t, pool, store, 0);
    t.mock.restoreAll();
    const { o } = await run(t, pool, store, 1);
    assert.equal(o.putTotal, 0);
    assert.equal(o.deleteTotal, 0);
    for (const n of Object.values(o.puts)) assert.equal(n, 0);
    for (const n of Object.values(o.deletes)) assert.equal(n, 0);
    assert.ok(Object.keys(o.puts).includes("state"));
  });
}

test("a put that rejects is not counted", async (t) => {
  const store = fakeKV();
  const real = store.put;
  store.put = async (k, v, opts) => {
    if (k === "state") throw new Error("kv down");
    return real(k, v, opts);
  };
  const { o, error } = await run(t, NOS, store);
  assert.match(String(error?.message), /kv down/);
  assert.equal(o.puts.state, 0);
  assert.equal(o.puts.token, 1);
  assert.equal(o.putTotal, 1);
});

test("deletes are counted apart from puts, only when they succeed", async (t) => {
  const store = fakeKV({
    [keyOf(NOS, "token")]: "cached",
    [keyOf(NOS, "state")]: st(NOS, { goods: 2, cursor: 0 }),
    [keyOf(NOS, "skips")]: JSON.stringify({ count: 1, notified: false }),
  });
  const { o } = await run(t, NOS, store);
  assert.equal(o.deletes.skips, 1);
  assert.equal(o.deleteTotal, 1);
  assert.equal(o.puts.skips, 0);
});

test("the kvwrites line holds no token value, topic, or prefixed key", async (t) => {
  const { lines } = await run(t, MAC, fakeKV());
  const line = lines.find((l) => l.startsWith("kvwrites "));
  assert.ok(!line.includes(LIVE_TOKEN));
  assert.ok(!line.includes("ghs_"));
  assert.ok(!line.includes(MAC.prefix));
  assert.ok(!line.includes("topic-secret"));
});
