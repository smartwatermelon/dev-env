// Issue #333: a quiet tick writes no KV, and the predicted rotation still covers every repo.
import { test } from "node:test";
import assert from "node:assert/strict";
import { fakeKV, pkcs8Pem, GH, NOW } from "./fakes.js";
import {
  worldFor,
  setupFor,
  st,
  keyOf,
  stateFor,
  runnersKey,
  runnerFor,
  repoUrlFor,
} from "./pool-world.js";
import { CAP, PERIOD_MS, nextRotation, predictStart } from "../src/index.js";
import { POOLS } from "../src/pools.js";

const NOS = POOLS.nos;
const MAC = POOLS.swmMacos;
// Active repo counts on 2026-12-09; neither is a multiple of its stride.
const COUNT = { [NOS.id]: 16, [MAC.id]: 26 };
const names = (n) => Array.from({ length: n }, (_, r) => `r${r}`);
const quietRepos = (n) => Object.fromEntries(names(n).map((r) => [r, []]));
const at = (t) => NOW + t * PERIOD_MS;
const mintKey = (pool) =>
  `POST ${GH}/app/installations/${pool === NOS ? 77 : 88}/access_tokens`;

// Repos whose queued list this tick read, in scan order.
const scannedBy = (s, pool) =>
  s.f.calls
    .filter((c) => c.url.includes("status=queued"))
    .map((c) => c.url.split(`/repos/${pool.org}/`)[1].split("/")[0]);
const listedBy = (s) =>
  s.f.calls
    .filter((c) => c.url.includes("status=failure"))
    .map((c) => c.url.split("/repos/smartwatermelon/")[1].split("/")[0]);
const putsOf = (s, pool, k) =>
  s.store.puts.filter((p) => p.key === keyOf(pool, k)).length;

let pems;
async function keys() {
  pems ??= { nos: (await pkcs8Pem()).pem, swm: (await pkcs8Pem()).pem };
  return { APP_KEY_PKCS8: pems.nos, SWM_APP_KEY_PKCS8: pems.swm };
}

// One tick of a quiet pool on a shared store. mint drops the cached token first, as its TTL would.
async function quietTick(pool, store, t, { mint = false, world = {} } = {}) {
  if (mint) store.map.delete(keyOf(pool, "token"));
  const routes = worldFor(pool, {
    repos: quietRepos(COUNT[pool.id]),
    now: at(t),
    extra: { [mintKey(pool)]: { status: 201, json: { token: `ghs_${t}` } } },
    ...world,
  });
  const s = setupFor(pool, routes, {}, await keys(), store);
  const before = store.puts.length;
  const opsBefore = store.ops.length;
  await s.tick(at(t));
  assert.deepEqual(s.f.unexpected, []);
  const used = s.f.calls.length + store.ops.length - opsBefore;
  assert.ok(used <= CAP, `subrequests ${used}`);
  return {
    s,
    scanned: scannedBy(s, pool),
    listed: pool.rerunLost ? listedBy(s) : [],
    puts: store.puts.slice(before).map((p) => p.key),
  };
}

const freshStore = (pool) =>
  fakeKV({
    [keyOf(pool, "token")]: "ghs_cached",
    // A steady quiet state as the deployed Worker saved it: goods at the need, old cursor.
    [keyOf(pool, "state")]: st(pool, { goods: 2, cursor: 0 }),
  });

for (const pool of [NOS, MAC]) {
  test(`${pool.id}: second and third quiet ticks write no state`, async () => {
    const store = freshStore(pool);
    const first = await quietTick(pool, store, 0);
    // The old cursor would have moved: one tick does not reach every repo.
    assert.ok(first.scanned.length < COUNT[pool.id], `${first.scanned.length}`);
    for (const t of [1, 2]) {
      const { puts, scanned } = await quietTick(pool, store, t);
      assert.ok(scanned.length < COUNT[pool.id]);
      assert.deepEqual(puts, [], `tick ${t} puts`);
    }
  });

  test(`${pool.id}: a quiet tick that mints scans more than the stride`, async () => {
    // The stride is a quiet mint tick's scan minus a margin of 1 (pools.js).
    const store = freshStore(pool);
    const { scanned, listed } = await quietTick(pool, store, 0, { mint: true });
    assert.equal(scanned.length, pool.scanStride + 1);
    const again = await quietTick(pool, store, 1, { mint: true });
    assert.equal(again.scanned.length, pool.scanStride + 1);
    // Only the token is written.
    assert.deepEqual(again.puts, [keyOf(pool, "token")]);
    // The lost phase on a tick with no state put lists 9: more than its stride of 8.
    if (pool.rerunLost) assert.ok(again.listed.length > pool.lostStride);
    assert.ok(listed.length >= (pool.lostStride ?? 0));
  });

  test(`${pool.id}: quiet ticks revisit every repo as often as the stored cursor did`, async () => {
    // Today's stored cursor: NOS 12 of 16 a tick (2 ticks), swm-macos 9 of 26 (3 ticks); see the report for 4.
    const window = { [NOS.id]: 2, [MAC.id]: 4 }[pool.id];
    const store = freshStore(pool);
    const seen = [];
    const lists = [];
    for (let t = 0; t < 30; t += 1) {
      const r = await quietTick(pool, store, t, { mint: t % 5 === 0 });
      seen.push(new Set(r.scanned));
      lists.push(new Set(r.listed));
    }
    for (let t = 0; t + window <= seen.length; t += 1) {
      const covered = new Set(seen.slice(t, t + window).flatMap((x) => [...x]));
      assert.equal(
        covered.size,
        COUNT[pool.id],
        `ticks ${t}..${t + window - 1}`,
      );
    }
    if (pool.rerunLost) {
      // Lost phase: 9 lists of 26 a tick today (well, 8 with the state put), stride 8: 4 ticks.
      for (let t = 0; t + 4 <= lists.length; t += 1) {
        const covered = new Set(lists.slice(t, t + 4).flatMap((x) => [...x]));
        assert.equal(covered.size, COUNT[pool.id], `lost ticks ${t}..${t + 3}`);
      }
    }
  });

  test(`${pool.id}: tightest budget still scans every repo in turn`, async () => {
    // On the fallback with every runner busy (neutral) and a skips record: the largest cached-token reserve.
    const n = COUNT[pool.id];
    const busy = [runnerFor(pool, "a", true), runnerFor(pool, "b", true)];
    const store = fakeKV({
      [keyOf(pool, "token")]: "ghs_cached",
      [keyOf(pool, "state")]: st(pool, { lastVar: pool.fallback }),
    });
    const covered = new Set();
    let min = Infinity;
    let ticks = 0;
    while (covered.size < n && ticks < n + 1) {
      store.map.set(keyOf(pool, "skips"), JSON.stringify({ count: 1 }));
      const r = await quietTick(pool, store, ticks, {
        world: { varValue: pool.fallback, runners: busy },
      });
      assert.equal(stateFor(pool, store).lastVar, pool.fallback);
      assert.ok(r.scanned.length >= 1);
      min = Math.min(min, r.scanned.length);
      for (const x of r.scanned) covered.add(x);
      ticks += 1;
    }
    assert.equal(covered.size, n);
    assert.ok(ticks <= Math.ceil(n / min), `${ticks} ticks, ${min} a tick`);
  });

  test(`${pool.id}: a real change in decision state still writes state`, async () => {
    const store = freshStore(pool);
    await quietTick(pool, store, 0);
    const { puts } = await quietTick(pool, store, 1, {
      world: { runners: [] },
    });
    assert.ok(puts.includes(keyOf(pool, "state")), puts.join());
    assert.equal(stateFor(pool, store).misses, 1);
  });

  test(`${pool.id}: a skipped tick leaves no gap in the rotation`, async () => {
    const n = COUNT[pool.id];
    const store = freshStore(pool);
    const first = await quietTick(pool, store, 0);
    const start = Number(first.scanned[0].slice(1));
    // Tick 1 is skipped: the runners call fails.
    const skipped = await quietTick(pool, store, 1, {
      world: { extra: { [runnersKey(pool)]: { status: 502 } } },
    });
    assert.deepEqual(skipped.scanned, []);
    assert.ok(skipped.puts.includes(keyOf(pool, "skips")));
    const third = await quietTick(pool, store, 2);
    // Tick 2 starts where tick 1 would have started, not one stride later.
    assert.equal(third.scanned[0], `r${(start + pool.scanStride) % n}`);
    assert.equal(store.map.has(keyOf(pool, "skips")), false);
    // And the tick after it is predicted from there.
    const fourth = await quietTick(pool, store, 3);
    assert.equal(fourth.scanned[0], `r${(start + 2 * pool.scanStride) % n}`);
  });

  test(`${pool.id}: old state with a cursor keeps its place`, async () => {
    const store = freshStore(pool);
    store.map.set(keyOf(pool, "state"), st(pool, { goods: 2, cursor: 5 }));
    const r = await quietTick(pool, store, 0);
    assert.equal(r.scanned[0], "r5");
    const saved = stateFor(pool, store);
    assert.equal("cursor" in saved, false);
    const next = await quietTick(pool, store, 1);
    assert.equal(next.scanned[0], `r${5 + pool.scanStride}`);
    assert.deepEqual(next.puts, []);
  });

  test(`${pool.id}: quiet day write count`, async () => {
    // 144 ticks; the token expires every 5 ticks (TTL 3000 s), as in production.
    const store = freshStore(pool);
    const byKey = {};
    for (let t = 0; t < 144; t += 1) {
      const { puts } = await quietTick(pool, store, t, { mint: t % 5 === 4 });
      for (const k of puts) byKey[k] = (byKey[k] ?? 0) + 1;
    }
    const total = Object.values(byKey).reduce((a, b) => a + b, 0);
    // One state write on the first tick (old cursor state migrates), then only tokens.
    assert.equal(byKey[keyOf(pool, "state")], 1);
    // Ticks 4, 9, ... 139 mint: 28 (about 29 a day in production, TTL 3000 s).
    assert.equal(byKey[keyOf(pool, "token")], 28);
    assert.ok(
      (byKey[keyOf(pool, "lostChecked")] ?? 0) <= 1,
      JSON.stringify(byKey),
    );
    assert.ok(total <= 31, JSON.stringify(byKey));
  });
}

test("down sweep ends only after every repo was scanned", async () => {
  // missed: a cron run that never happened (tick 2), so the next tick index jumps by 2.
  for (const [pool, missed] of [
    [NOS, false],
    [MAC, false],
    [NOS, true],
    [MAC, true],
  ]) {
    const n = COUNT[pool.id];
    const inProgress = Object.fromEntries(
      names(n).map((r, i) => [r, [{ id: 100 + i, age: 30 }]]),
    );
    const routes = worldFor(pool, { runners: [], inProgress });
    const store = fakeKV({
      [keyOf(pool, "token")]: "ghs_cached",
      [keyOf(pool, "state")]: st(pool, { misses: 1 }),
    });
    const scanned = new Set();
    let ended = false;
    for (let i = 0; i < 3 * n && !ended; i += 1) {
      const t = missed && i >= 2 ? i + 1 : i;
      // The lost phase lists failed runs since 6 hours before each tick.
      const failedNow = worldFor(pool, { repos: quietRepos(n), now: at(t) });
      for (const [k, v] of Object.entries(failedNow)) {
        if (k.includes("status=failure")) routes[k] = v;
      }
      const s = setupFor(pool, routes, {}, {}, store);
      const opsBefore = store.ops.length;
      await s.tick(at(t));
      assert.deepEqual(s.f.unexpected, []);
      assert.ok(s.f.calls.length + store.ops.length - opsBefore <= CAP);
      for (const r of scannedBy(s, pool)) scanned.add(r);
      for (const c of s.f.calls.filter((x) => x.key.endsWith("/cancel"))) {
        const r = c.url.match(/\/(r\d+)\/actions\/runs\//)[1];
        routes[
          `GET ${repoUrlFor(pool, r)}?status=in_progress&per_page=100&exclude_pull_requests=true`
        ] = { json: { workflow_runs: [] } };
        routes[`GET ${c.url.replace(/\/cancel$/, "")}`] = {
          json: { status: "in_progress" },
        };
      }
      routes[`GET ${GH}/orgs/${pool.org}/actions/variables/${pool.variable}`] =
        { json: { value: pool.fallback } };
      ended = stateFor(pool, store).downSweepLeft === 0;
      if (ended) assert.equal(scanned.size, n, `${pool.id} ended at tick ${t}`);
    }
    assert.ok(ended, `${pool.id} sweep never ended`);
  }
});

test("nextRotation: overlap advances by the stride only", () => {
  const n = 16;
  const stride = 10;
  const rot = { base: 3, tick: 100 };
  // A tick that scans 12 (more than the stride) keeps the prediction and counts 10 new repos.
  assert.equal(predictStart(rot, 101, stride) % n, 13);
  const full = nextRotation(rot, { start: 13, done: 12, n, tick: 101, stride });
  assert.deepEqual(full, { rot, advance: 10 });
  // A short tick rebases for the next tick and counts what it scanned.
  const short = nextRotation(rot, { start: 13, done: 4, n, tick: 101, stride });
  assert.deepEqual(short, { rot: { base: 1, tick: 102 }, advance: 4 });
  // All repos scanned: the whole set is covered.
  assert.equal(
    nextRotation(rot, { start: 13, done: 16, n, tick: 101, stride }).advance,
    16,
  );
  // A start that is not the prediction (after a skip, or old state) rebases on this tick.
  assert.deepEqual(
    nextRotation(rot, { start: 5, done: 12, n, tick: 101, stride }),
    { rot: { base: 5, tick: 101 }, advance: 10 },
  );
  assert.deepEqual(
    nextRotation(null, { start: 0, done: 0, n: 0, tick: 7, stride }),
    {
      rot: { base: 0, tick: 7 },
      advance: 0,
    },
  );
});

test("both crons fire every PERIOD_MS", () => {
  // The rotation predicts each tick's start in PERIOD_MS steps.
  assert.equal(PERIOD_MS, 10 * 60000);
  assert.equal(NOS.cron, "*/10 * * * *");
  const minutes = MAC.cron.split(" ")[0].split(",").map(Number);
  assert.equal(minutes.length, 6);
  minutes.forEach((m, i) => assert.equal(m, minutes[0] + 10 * i));
});
