import { decide } from "./decide.js";
import * as gh from "./github.js";
import {
  APPS,
  POOLS,
  ALERT_CLASS,
  PRIORITY,
  poolForCron,
  appEnv,
} from "./pools.js";
import {
  LOST_WINDOW_MS,
  lostCandidate,
  lostRunner,
  pruneChecked,
} from "./lost.js";

// Free plan allows 50 subrequests a run; KV calls are counted too, for headroom.
export const CAP = 40;
// Kept free while scanning: var PATCH, var POST fallback, ntfy, state put.
const RESERVE_REQUIRED = 4;
// Kept free during optional work: the pendingReruns put.
const RESERVE_FINAL = 1;
// Left free by the scan when a sweep or rerun is likely; unscanned repos wait for the rotation.
const OPTIONAL_SHARE = 10;
// A pending run is dropped after this many failed status or rerun calls.
const MAX_ATTEMPTS = 6;
const TOKEN_TTL = 3000;
// Skipped ticks in a row (about 1 hour, A4) before the one W-BLIND page.
const SKIP_ALERT = 6;
// Sends per alert. A tick sends at most three (a page, a fixed notice, a drill); retries stop at the budget.
const NTFY_TRIES = 3;
// Lost-runner phase, per probe: the jobs GET, the lostChecked put, the rerun POST, and the last lostChecked put.
const PROBE_COST = 4;
// Left free by the scan on a rerunLost pool: the lostChecked get, one failed-runs list, one probe.
const LOST_SHARE = 1 + 1 + PROBE_COST;
// lostChecked also holds the lost-phase rotation under this key; a "<repo>#<runId>" key can never equal it.
const CURSOR_KEY = "_cursor";
// Both pool crons fire every 10 minutes; the tick index numbers the ticks (#333).
export const PERIOD_MS = 10 * 60000;
const tickOf = (now) =>
  Number.isFinite(now) ? Math.floor(now / PERIOD_MS) : 0;
const mod = (x, n) => (n > 0 ? ((x % n) + n) % n : 0);
const validRot = (rot) =>
  Number.isInteger(rot?.base) && Number.isInteger(rot?.tick);

/** Predicted start (not reduced mod n) of a rotation {base, tick} at this tick: base plus one stride per tick. */
export function predictStart(rot, tick, stride) {
  return rot.base + Math.max(0, tick - rot.tick) * stride;
}

/**
 * Rotation to store after a pass from start that covered done repos, and how far it advanced.
 * A pass of a full stride keeps the prediction. A shorter one rebases the next tick on the first repo it missed.
 */
export function nextRotation(rot, { start, done, n, tick, stride }) {
  if (n === 0)
    return { rot: validRot(rot) ? rot : { base: 0, tick }, advance: 0 };
  if (done >= Math.min(stride, n)) {
    const kept =
      validRot(rot) && mod(predictStart(rot, tick, stride), n) === start;
    return {
      rot: kept ? rot : { base: start, tick },
      advance: done >= n ? n : stride,
    };
  }
  return { rot: { base: mod(start + done, n), tick: tick + 1 }, advance: done };
}

// JSON with sorted keys, so a change of key order alone is not a change.
function canon(v) {
  if (Array.isArray(v)) return `[${v.map(canon).join(",")}]`;
  if (v && typeof v === "object") {
    const keys = Object.keys(v)
      .filter((k) => v[k] !== undefined)
      .sort();
    return `{${keys.map((k) => `${JSON.stringify(k)}:${canon(v[k])}`).join(",")}}`;
  }
  return JSON.stringify(v ?? null);
}

// Logs name the failed call and status only, never a URL, token or topic.
const describe = (e) =>
  e instanceof gh.GitHubError ? e.message : (e?.name ?? "Error");
const log = (msg, e) => console.log(e ? `${msg} (${describe(e)})` : msg);
const runKey = (p) => `${p.repo}#${p.runId}`;

function makeBudget(cap) {
  let used = 0;
  return {
    take() {
      used += 1;
    },
    canAfford(n) {
      return used + n <= cap;
    },
  };
}

// Fixed key classes for the write counter (#333). A key outside the set counts as "other"; a name is never logged.
const KV_CLASSES = [
  "state",
  "pendingReruns",
  "skips",
  "token",
  "drill",
  "drill-result",
  "lostChecked",
];
const tally = () => ({
  put: Object.fromEntries([...KV_CLASSES, "other"].map((c) => [c, 0])),
  delete: Object.fromEntries([...KV_CLASSES, "other"].map((c) => [c, 0])),
});
const sum = (o) => Object.values(o).reduce((a, b) => a + b, 0);

/** One tick for one pool. deps: {fetch, now, pool}. Logs one kvwrites line per tick: successful puts and deletes by class. */
export async function runTick(env, deps) {
  const counts = tally();
  let untouched = false;
  try {
    untouched = (await tickBody(env, deps, counts)) === "unconfigured";
  } finally {
    // A pool without its secrets touches nothing and stays silent, as before.
    if (!untouched)
      log(
        `kvwrites ${JSON.stringify({
          pool: (deps.pool ?? POOLS.nos).id,
          puts: counts.put,
          deletes: counts.delete,
          putTotal: sum(counts.put),
          deleteTotal: sum(counts.delete),
        })}`,
      );
  }
}

/** Every fetch and KV call is counted against CAP. */
async function tickBody(
  env,
  { fetch: rawFetch, now, pool = POOLS.nos },
  counts,
) {
  // An optional pool without its App secrets touches nothing: no fetch, no KV, not even the skips counter.
  const app = appEnv(env, pool);
  if (!app && pool.optional) {
    log(`pool ${pool.id} not configured: App secrets missing`);
    return "unconfigured";
  }
  // Other pools mint from their own App's raw values, so a missing secret fails the mint and goes through skipTick.
  const a = APPS[pool.app];
  const creds = app ?? {
    APP_ID: env[a.idKey],
    INSTALLATION_ID: env[a.installKey],
    APP_KEY_PKCS8: env[a.keyKey],
  };
  const budget = makeBudget(CAP);
  const fetchFn = (url, init) => {
    budget.take();
    return rawFetch(url, init);
  };
  // Every key carries the pool prefix; NOS has none, so its keys are unchanged.
  const key = (k) => `${pool.prefix}${k}`;
  const kv = {
    get(k) {
      budget.take();
      return env.STATE.get(key(k));
    },
    async put(k, v, opts) {
      budget.take();
      await env.STATE.put(key(k), v, opts);
      counts.put[KV_CLASSES.includes(k) ? k : "other"] += 1;
    },
    async delete(k) {
      budget.take();
      await env.STATE.delete(key(k));
      counts.delete[KV_CLASSES.includes(k) ? k : "other"] += 1;
    },
  };

  const stateRaw = await kv.get("state");
  const stored = parseOr(stateRaw, null, "state");
  const prev = stored ?? { lastVar: null, misses: 0, goods: 0 };
  // A missing or corrupt state is always written; otherwise only a changed one (#333).
  const prevCanon = stored === null ? null : canon(stored);
  const pendingRaw = await kv.get("pendingReruns");
  const pending = parseOr(pendingRaw, [], "pendingReruns");
  // Skip tracking lives outside state, which a skipped tick must not touch. A good tick only reads it.
  const skipsRaw = await kv.get("skips");
  const skips = parseOr(skipsRaw, null, "skips");
  // Scan rotation: predicted from the tick time, so a quiet tick stores no cursor. Old state's cursor is a base for this tick.
  const tick = tickOf(now);
  const rot = validRot(prev.rotation)
    ? prev.rotation
    : { base: Number.isInteger(prev.cursor) ? prev.cursor : 0, tick };
  // A down sweep goes on from where its last pass ended, even after a missed cron run (state is written every sweep tick).
  const sweeping =
    prev.lastVar === pool.fallback &&
    (prev.downSweepLeft ?? 0) > 0 &&
    Number.isInteger(prev.sweepNext);
  // After skipped ticks, start where the first of them would have, so the skips leave no repo out.
  const scanPos = Number.isInteger(skips?.scanPos)
    ? skips.scanPos
    : sweeping
      ? prev.sweepNext
      : predictStart(rot, tick, pool.scanStride);
  // A drill request sends one test alert after the state put. Value "page" tests the page priority (G3).
  const drill = await kv.get("drill");
  // ntfy.sh drops many Worker connections (522), so retry network errors and 5xx.
  // Without the token, Worker posts share one exhausted IP quota (429).
  const headers = { "Content-Type": "text/plain" };
  if (env.NTFY_TOKEN) headers.Authorization = `Bearer ${env.NTFY_TOKEN}`;
  let notifyTries = 0;
  // R7: log each alert's class; the line never holds the topic or token. A removed kind (class none) is logged only.
  const logClass = (cls, kind) =>
    log(`ALERT class=${cls} pool=${pool.alertName} kind=${kind}`);
  const notify = async (kind) => {
    const cls = ALERT_CLASS[kind];
    logClass(cls, kind);
    if (cls === "none") return false;
    const h = { ...headers, Priority: String(PRIORITY[cls]) };
    if (pool.links[kind]) h.Click = pool.links[kind];
    const init = { method: "POST", headers: h, body: pool.messages[kind] };
    notifyTries = 0;
    for (let i = 1; i <= NTFY_TRIES && budget.canAfford(1); i += 1) {
      notifyTries = i;
      try {
        const res = await fetchFn(`https://ntfy.sh/${env.NTFY_TOPIC}`, init);
        if (res.ok) return true;
        log(`ntfy failed: HTTP ${res.status} (try ${i})`);
        if (res.status < 500) return false;
      } catch (e) {
        log(`ntfy failed (try ${i})`, e);
      }
    }
    return false;
  };
  // Skipped tick: count it; W-BLIND at SKIP_ALERT (cause of this tick), W-BLOCKED at once on a failed failover write. One page per streak.
  const skipTick = async (msg, e, writeFailed = false) => {
    log(msg, e);
    const count = (skips?.count ?? 0) + 1;
    let notified = skips?.notified === true;
    const kind = writeFailed
      ? "blocked"
      : keyRefused(e)
        ? "blindKey"
        : "blindOther";
    if (writeFailed || count >= SKIP_ALERT) {
      if (!notified) {
        notified = await notify(kind);
      } else if (writeFailed || count === SKIP_ALERT) {
        logClass("none", kind);
      }
    }
    // The skips record (written anyway) keeps the first skipped tick's start for the next good tick.
    await kv.put("skips", JSON.stringify({ count, notified, scanPos }));
  };

  let token = null;
  let cached = false;
  const mint = async () => {
    token = await gh.appToken(creds, fetchFn, now);
    cached = false;
    await kv.put("token", token, { expirationTtl: TOKEN_TTL });
  };
  // A cached token that gets 401 is dropped and re-minted once (4 calls; optional work needs budget for them).
  const withToken = async (fn, optionalWork = false) => {
    try {
      return await fn(token);
    } catch (e) {
      if (!(e instanceof gh.GitHubError && e.status === 401 && cached)) throw e;
      if (optionalWork && !budget.canAfford(4 + RESERVE_FINAL)) throw e;
      await kv.delete("token");
      await mint();
      return fn(token);
    }
  };

  // Required phase: any failure skips the tick; state, pendingReruns and GitHub stay untouched (the token cache may change).
  const sweepLikely =
    pending.length > 0 ||
    prev.lastVar === pool.fallback ||
    prev.lastVar === null ||
    (prev.misses ?? 0) >= 1;
  const scanReserve =
    RESERVE_REQUIRED +
    (skips ? 2 : 0) +
    (sweepLikely ? OPTIONAL_SHARE : 0) +
    (pool.rerunLost ? LOST_SHARE : 0);
  let observed;
  let scan;
  let repoOldest;
  try {
    token = await kv.get("token");
    cached = Boolean(token);
    if (!token) await mint();
    const runners = await withToken((t) => gh.getRunners(t, fetchFn, pool));
    const varValue = await withToken((t) => gh.getVar(t, fetchFn, pool));
    const canFetch = (n) => budget.canAfford(n + scanReserve);
    scan = await withToken((t) =>
      gh.scanQueue(t, fetchFn, { cursor: scanPos, canFetch }, pool),
    );
    repoOldest = mergeOldest(scan, prev.repoOldest ?? {});
    const times = Object.values(repoOldest);
    observed = {
      varValue,
      runners,
      oldestQueuedMinutes:
        times.length > 0 ? (now - Math.min(...times)) / 60000 : null,
      now,
    };
  } catch (e) {
    await skipTick("tick skipped: input failed", e);
    return;
  }

  const decision = decide(prev, observed, {
    selfHosted: pool.label,
    fallback: pool.fallback,
  });
  // One line per tick for Workers Logs: what the tick saw and decided. Names and counts only; no token, no topic.
  log(
    `tick ${JSON.stringify({
      pool: pool.id,
      varValue: observed.varValue,
      runners: observed.runners.map((r) => ({ name: r.name, busy: r.busy })),
      oldestQueuedMinutes:
        observed.oldestQueuedMinutes === null
          ? null
          : Math.round(observed.oldestQueuedMinutes),
      repoOldest: Object.keys(repoOldest),
      scanned: scan.repos.length,
      total: scan.all.length,
      scanPos,
      misses: decision.next.misses,
      goods: decision.next.goods,
      sameBusyTicks: decision.next.sameBusyTicks,
      flaps: decision.next.flaps,
      setVar: decision.setVar,
      notify: decision.notify,
      page: decision.page,
      rerunStuck: decision.rerunStuck,
    })}`,
  );
  if (decision.setVar) {
    try {
      await withToken((t) => gh.setVar(t, decision.setVar, fetchFn, pool));
    } catch (e) {
      // State is not saved, so the next tick sees the same variable and decides again.
      await skipTick(
        "tick skipped: var write failed",
        e,
        decision.setVar === pool.fallback,
      );
      return;
    }
  }
  const n = scan.all.length;
  const start = mod(scanPos, n);
  const rotated = nextRotation(rot, {
    start,
    done: scan.repos.length,
    n,
    tick,
    stride: pool.scanStride,
  });
  // After a down switch, in_progress mimolette jobs stay in the sweep until the rotation covered every repo.
  // Each tick's pass starts where the last one's prediction ended, so a tick adds only what it advanced.
  const fallback = decision.next.lastVar === pool.fallback;
  const prevLeft = fallback ? (prev.downSweepLeft ?? 0) : 0;
  const downSweep = decision.rerunStuck || prevLeft > 0;
  const downSweepLeft = Math.max(
    0,
    (decision.rerunStuck ? n : prevLeft) - rotated.advance,
  );
  // State goes before ntfy: a failed state put loses at most one alert and never sends two.
  const saved = {
    ...decision.next,
    rotation: rotated.rot,
    repoOldest,
    downSweepLeft,
    ...(downSweepLeft > 0 && { sweepNext: mod(start + rotated.advance, n) }),
  };
  if (canon(saved) !== prevCanon) await kv.put("state", JSON.stringify(saved));
  // Transitions (down, recovered, online, held) are removed alerts: logged with class none, never sent.
  if (decision.notify) await notify(decision.notify);
  if (decision.page) {
    const sent = await notify(decision.page);
    // A page is marked sent only when ntfy took it: one more state put, on that failure only, so the next tick retries.
    if (!sent && budget.canAfford(1)) {
      const undo =
        decision.page === "long"
          ? { fallbackPaged: false }
          : { flapPagedAt: prev.flapPagedAt ?? null };
      await kv.put("state", JSON.stringify({ ...saved, ...undo }));
    }
  }
  // W-OK only after a page in this incident: W-LONG (state) or W-BLOCKED/W-BLIND (skips). One notice even if both closed.
  if (decision.fixed || skips?.notified === true) await notify("fixed");
  if (skips) await kv.delete("skips");
  if (drill !== null) {
    const mode = drill === "page" ? "page" : "quiet";
    const kind = mode === "page" ? "drillPage" : "drill";
    const ok = await notify(kind);
    await kv.put(
      "drill-result",
      JSON.stringify({
        at: new Date(now).toISOString(),
        ok,
        tries: notifyTries,
        mode,
      }),
    );
    await kv.delete("drill");
  }

  // Optional phase. A budget skip leaves work for the next tick; 401/403/429 stop the phase.
  let stopped = false;
  const optional = async (fn, reserve) => {
    if (stopped || !budget.canAfford(1 + reserve)) return { skipped: true };
    try {
      return { ok: true, value: await withToken(fn, true) };
    } catch (e) {
      log("optional call failed", e);
      const status = e instanceof gh.GitHubError ? e.status : 0;
      if (status === 401 || status === 403 || status === 429) stopped = true;
      return { ok: false, status };
    }
  };

  // Pending runs: re-run once completed; drop after MAX_ATTEMPTS failures. Unchecked entries go first next tick.
  const waiting = [];
  const next = [];
  const failed = (p) => {
    const attempts = (p.attempts ?? 0) + 1;
    if (attempts >= MAX_ATTEMPTS) {
      log(`pending dropped after ${attempts} failures: ${runKey(p)}`);
    } else {
      next.push({ ...p, attempts });
    }
  };
  for (const p of pending) {
    const run = await optional(
      (t) => gh.getRun(t, p.repo, p.runId, fetchFn),
      RESERVE_FINAL,
    );
    if (run.skipped) waiting.push(p);
    else if (!run.ok) failed(p);
    else if (run.value?.status !== "completed") next.push(p);
    else if ((run.value.run_attempt ?? 1) >= 2) continue;
    else if (rerunnable(run.value.conclusion, p)) {
      const rr = await optional(
        (t) => gh.rerunFailed(t, p.repo, p.runId, fetchFn),
        RESERVE_FINAL,
      );
      if (rr.skipped) waiting.push(p);
      else if (!rr.ok) failed(p);
    }
  }

  // Plan cancels within the budget: each planned run keeps one call for its cancel.
  const planned = [];
  if (decision.rerunStuck || decision.next.lastVar === pool.fallback) {
    const statuses = downSweep ? ["queued", "in_progress"] : ["queued"];
    const candidates = [];
    for (const r of scan.repos) {
      for (const run of r.runs) {
        // A re-run attempt already moved once; never cancel it again.
        if (run.run_attempt >= 2) continue;
        candidates.push({ repo: r.repo, id: run.id, jobs: r.jobs.get(run.id) });
      }
    }
    candidates.sort((a, b) => (a.jobs ? 0 : 1) - (b.jobs ? 0 : 1));
    for (const c of candidates) {
      let jobs = c.jobs;
      if (!jobs) {
        const r = await optional(
          (t) => gh.getJobs(t, c.repo, c.id, fetchFn),
          RESERVE_FINAL + planned.length + 1,
        );
        if (r.skipped) break;
        if (!r.ok) continue;
        jobs = r.value;
      }
      if (gh.mimoletteJobs(jobs, statuses, pool).length === 0) continue;
      if (!budget.canAfford(RESERVE_FINAL + planned.length + 1)) break;
      planned.push({
        repo: c.repo,
        runId: c.id,
        ...(downSweep && { down: true }),
      });
    }
  }

  // Pending is written before any cancel, so a later failure cannot strand a cancelled run.
  const kept = [...waiting, ...next];
  const known = new Set(kept.map(runKey));
  const toWrite = [
    ...kept,
    ...planned
      .filter((p) => !known.has(runKey(p)))
      .map((p) => ({ ...p, attempts: 0 })),
  ];
  if (JSON.stringify(toWrite) !== JSON.stringify(pending)) {
    await kv.put("pendingReruns", JSON.stringify(toWrite));
  }
  for (const p of planned) {
    await optional((t) => gh.cancelRun(t, p.repo, p.runId, fetchFn), 0);
  }

  // Lost runners, after the cancels so the sweep keeps its budget. NOS has no rerunLost, so its tick ends above.
  if (!pool.rerunLost || scan.all.length === 0) return;
  if (stopped || !budget.canAfford(LOST_SHARE)) return;
  const loaded = parseOr(await kv.get("lostChecked"), {}, "lostChecked");
  const { [CURSOR_KEY]: savedRot, ...entries } = loaded ?? {};
  const lostChecked = pruneChecked(entries, now);
  let dirty = Object.keys(lostChecked).length !== Object.keys(entries).length;
  const sinceIso = new Date(now - LOST_WINDOW_MS).toISOString();
  // Runs the pending list re-runs (a down-sweep run can fail first) are left to it, so no run gets two re-runs.
  const pendingKeys = new Set([...pending, ...toWrite].map(runKey));
  // Own rotation, as the scan's (an old number is a base). A tick with no lost phase leaves its repos to the next lap.
  const lostRot = validRot(savedRot)
    ? savedRot
    : { base: Number.isInteger(savedRot) ? savedRot : 0, tick };
  const lostStart = mod(predictStart(lostRot, tick, pool.lostStride), n);
  let listed = 0;
  const rotNow = () =>
    nextRotation(lostRot, {
      start: lostStart,
      done: listed,
      n,
      tick,
      stride: pool.lostStride,
    }).rot;
  let savedCanon = canon(savedRot ?? null);
  const save = () => {
    const r = rotNow();
    savedCanon = canon(r);
    return kv.put(
      "lostChecked",
      JSON.stringify({ ...lostChecked, [CURSOR_KEY]: r }),
    );
  };
  let out = false;
  for (let i = 0; i < n && !out; i += 1) {
    const repo = scan.all[(lostStart + i) % n];
    const list = await optional(
      (t) => gh.listFailedRuns(t, repo, sinceIso, fetchFn),
      PROBE_COST,
    );
    if (list.skipped) break;
    // Listed (or failed): counted as covered, even if its probes are cut short.
    listed = i + 1;
    if (!list.ok) continue;
    for (const run of list.value) {
      const k = `${repo}#${run.id}`;
      if (k in lostChecked || pendingKeys.has(k) || !lostCandidate(run))
        continue;
      const jobs = await optional(
        (t) => gh.getJobs(t, repo, run.id, fetchFn),
        PROBE_COST - 1,
      );
      if (jobs.skipped) {
        out = true;
        break;
      }
      // A failed jobs GET is not marked, so a later tick probes the run again.
      if (!jobs.ok) continue;
      lostChecked[k] = now;
      dirty = true;
      if (!lostRunner(run, jobs.value, pool)) continue;
      // Marked before the POST: a crash after it can never re-run the run twice.
      await save();
      dirty = false;
      const rr = await optional(
        (t) => gh.rerunFailed(t, repo, run.id, fetchFn),
        RESERVE_FINAL,
      );
      // No alert (plan decision 9): re-runs after a restart are routine.
      log(
        rr.ok ? `lost runner re-run: ${k}` : `lost runner re-run failed: ${k}`,
      );
    }
  }
  if ((dirty || canon(rotNow()) !== savedCanon) && budget.canAfford(1)) {
    await save();
  }
}

// A run we cancelled is re-run; a failure only when the down sweep cancelled it (a hung job can fail first).
function rerunnable(conclusion, entry) {
  return (
    conclusion === "cancelled" ||
    (conclusion === "failure" && entry.down === true)
  );
}

// W-BLIND-KEY: GitHub refused the sign-in (401, or a 403 that is not a rate limit). All else is W-BLIND-OTHER.
function keyRefused(e) {
  if (!(e instanceof gh.GitHubError)) return false;
  return e.status === 401 || (e.status === 403 && !e.rateLimited);
}

function parseOr(raw, fallback, key) {
  if (!raw) return fallback;
  try {
    return JSON.parse(raw);
  } catch {
    log(`corrupt KV value ignored: ${key}`);
    return fallback;
  }
}

// Per-repo oldest queued time: fresh for scanned repos, carried for the rest of the installation.
function mergeOldest(scan, carried) {
  const out = {};
  const scanned = new Set(scan.repos.map((r) => r.repo));
  for (const r of scan.repos) if (r.oldestAt !== null) out[r.repo] = r.oldestAt;
  for (const repo of scan.all) {
    if (!scanned.has(repo) && typeof carried[repo] === "number") {
      out[repo] = carried[repo];
    }
  }
  return out;
}

export default {
  // Each cron trigger is one pool, so each pool gets its own invocation and subrequest budget.
  async scheduled(event, env) {
    const pool = poolForCron(event?.cron);
    if (!pool) {
      log(`unknown cron: ${event.cron}`);
      return;
    }
    await runTick(env, {
      fetch: (url, init) => fetch(url, init),
      now: event?.scheduledTime ?? Date.now(),
      pool,
    });
  },
};
