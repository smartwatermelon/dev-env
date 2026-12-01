import { POOLS } from "./pools.js";

const API = "https://api.github.com";

/** Non-2xx from GitHub. `what` names the call; it never holds a token. */
export class GitHubError extends Error {
  constructor(what, status, rateLimited = false) {
    super(`${what}: HTTP ${status}`);
    this.what = what;
    this.status = status;
    this.rateLimited = rateLimited;
  }
}

// GitHub docs: a rate-limited 403/429 has x-ratelimit-remaining 0, a retry-after header, or a "secondary rate limit" message.
async function isRateLimited(res) {
  if (res.status === 429) return true;
  if (res.status !== 403) return false;
  if (res.headers.get("x-ratelimit-remaining") === "0") return true;
  if (res.headers.get("retry-after") !== null) return true;
  try {
    return /rate limit/i.test(await res.text());
  } catch {
    return false;
  }
}

function headers(auth) {
  return {
    Accept: "application/vnd.github+json",
    "X-GitHub-Api-Version": "2022-11-28",
    "User-Agent": "nos-runner-watchdog",
    Authorization: `Bearer ${auth}`,
  };
}

async function call(auth, method, path, what, fetchFn, body) {
  const init = { method, headers: headers(auth) };
  if (body !== undefined) {
    init.headers["Content-Type"] = "application/json";
    init.body = JSON.stringify(body);
  }
  const res = await fetchFn(`${API}${path}`, init);
  if (res.status < 200 || res.status > 299)
    throw new GitHubError(what, res.status, await isRateLimited(res));
  const text = await res.text();
  return text ? JSON.parse(text) : null;
}

const b64url = (bytes) =>
  btoa(String.fromCharCode(...new Uint8Array(bytes)))
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/, "");
const b64urlJson = (obj) =>
  b64url(new TextEncoder().encode(JSON.stringify(obj)));

function pemToDer(pem) {
  if (pem.includes("BEGIN RSA PRIVATE KEY")) {
    throw new Error(
      "APP_KEY_PKCS8 is PKCS1: convert with openssl pkcs8 -topk8 -nocrypt",
    );
  }
  const b64 = pem
    .replace(/-----(BEGIN|END) PRIVATE KEY-----/g, "")
    .replace(/\s+/g, "");
  return Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));
}

/** Signs an RS256 App JWT from the PKCS8 PEM key and mints an installation token. */
export async function appToken(env, fetchFn, now = Date.now()) {
  const key = await crypto.subtle.importKey(
    "pkcs8",
    pemToDer(env.APP_KEY_PKCS8),
    { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const iat = Math.floor(now / 1000) - 60;
  const head = b64urlJson({ alg: "RS256", typ: "JWT" });
  const claims = b64urlJson({ iat, exp: iat + 600, iss: String(env.APP_ID) });
  const input = `${head}.${claims}`;
  const sig = await crypto.subtle.sign(
    "RSASSA-PKCS1-v1_5",
    key,
    new TextEncoder().encode(input),
  );
  const path = `/app/installations/${env.INSTALLATION_ID}/access_tokens`;
  const out = await call(
    `${input}.${b64url(sig)}`,
    "POST",
    path,
    "mint token",
    fetchFn,
  );
  return out.token;
}

/** Online runners that carry the pool's label, as [{name, busy}]. */
export async function getRunners(token, fetchFn, pool = POOLS.nos) {
  const out = await call(
    token,
    "GET",
    `/orgs/${pool.org}/actions/runners?per_page=100`,
    "runners",
    fetchFn,
  );
  return (out.runners ?? [])
    .filter(
      (r) =>
        r.status === "online" &&
        (r.labels ?? []).some((l) => l.name === pool.label),
    )
    .map((r) => ({ name: r.name, busy: Boolean(r.busy) }));
}

/** The pool's variable value, or null when the variable does not exist. */
export async function getVar(token, fetchFn, pool = POOLS.nos) {
  try {
    const out = await call(
      token,
      "GET",
      `/orgs/${pool.org}/actions/variables/${pool.variable}`,
      "var get",
      fetchFn,
    );
    return out?.value ?? null;
  } catch (e) {
    if (e instanceof GitHubError && e.status === 404) return null;
    throw e;
  }
}

/** Updates the pool's variable; creates it when the update returns 404. */
export async function setVar(token, value, fetchFn, pool = POOLS.nos) {
  const body = { name: pool.variable, value, visibility: pool.visibility };
  try {
    await call(
      token,
      "PATCH",
      `/orgs/${pool.org}/actions/variables/${pool.variable}`,
      "var update",
      fetchFn,
      body,
    );
  } catch (e) {
    if (!(e instanceof GitHubError && e.status === 404)) throw e;
    await call(
      token,
      "POST",
      `/orgs/${pool.org}/actions/variables`,
      "var create",
      fetchFn,
      body,
    );
  }
}

export async function listRepos(token, fetchFn) {
  const out = await call(
    token,
    "GET",
    "/installation/repositories?per_page=100",
    "repos",
    fetchFn,
  );
  return (out.repositories ?? []).map((r) => r.full_name);
}

/** Runs in one repo with the given status, as [{id, created_at, run_attempt, status}]. */
export async function listRuns(token, repo, status, fetchFn) {
  // exclude_pull_requests shrinks each page, keeping JSON parsing inside the 10 ms CPU limit.
  const path = `/repos/${repo}/actions/runs?status=${status}&per_page=100&exclude_pull_requests=true`;
  const out = await call(token, "GET", path, `runs ${status}`, fetchFn);
  return (out.workflow_runs ?? []).map((r) => ({
    id: r.id,
    created_at: r.created_at,
    run_attempt: r.run_attempt ?? 1,
    status,
  }));
}

/** Failed runs created since sinceIso, newest first, with the run fields lostCandidate() reads. */
export async function listFailedRuns(token, repo, sinceIso, fetchFn) {
  const since = sinceIso.replace(/\.\d{3}Z$/, "Z");
  const path = `/repos/${repo}/actions/runs?status=failure&created=>=${since}&per_page=20&exclude_pull_requests=true`;
  const out = await call(token, "GET", path, "runs failure", fetchFn);
  return (out.workflow_runs ?? []).map((r) => ({
    id: r.id,
    // No default: a run without run_attempt is never re-run.
    run_attempt: r.run_attempt,
    conclusion: r.conclusion,
    head_repository: { full_name: r.head_repository?.full_name ?? null },
    repository: { full_name: r.repository?.full_name ?? null },
    actor: { login: r.actor?.login ?? null },
  }));
}

export async function getJobs(token, repo, runId, fetchFn) {
  const out = await call(
    token,
    "GET",
    `/repos/${repo}/actions/runs/${runId}/jobs?per_page=100`,
    "jobs",
    fetchFn,
  );
  return out.jobs ?? [];
}

/** Jobs for the pool's runner label that are still waiting or running. */
export function mimoletteJobs(
  jobs,
  statuses = ["queued", "in_progress"],
  pool = POOLS.nos,
) {
  return jobs.filter(
    (j) => statuses.includes(j.status) && (j.labels ?? []).includes(pool.label),
  );
}

// A multi-job run waiting on mimolette shows as in_progress, so both lists are read.
const SCAN_STATUSES = ["queued", "in_progress"];
// Runs whose jobs one repo scan may fetch; a mimolette job behind more hosted runs stays hidden.
export const MAX_JOB_PROBES = 3;

/** One repo: its waiting runs, then jobs run by run until a queued mimolette job. Null when canFetch(n) refuses. */
export async function scanRepo(
  token,
  repo,
  fetchFn,
  canFetch = () => true,
  pool = POOLS.nos,
) {
  // Ask for the worst case (lists + job probes) up front, so a started repo is never dropped half-read.
  if (!canFetch(SCAN_STATUSES.length + MAX_JOB_PROBES)) return null;
  const runs = [];
  for (const status of SCAN_STATUSES) {
    runs.push(...(await listRuns(token, repo, status, fetchFn)));
  }
  const jobs = new Map();
  let oldestAt = null;
  // Oldest first across both lists: a run whose first job started is in_progress with mimolette still queued.
  const ordered = [...runs].sort(
    (a, b) => Date.parse(a.created_at) - Date.parse(b.created_at),
  );
  for (const run of ordered.slice(0, MAX_JOB_PROBES)) {
    const list = await getJobs(token, repo, run.id, fetchFn);
    jobs.set(run.id, list);
    const queued = mimoletteJobs(list, ["queued"], pool);
    if (queued.length === 0) continue;
    oldestAt = Math.min(...queued.map((j) => Date.parse(j.created_at)));
    break;
  }
  return { repo, runs, jobs, oldestAt };
}

/** Scans repos in rotation from cursor until canFetch(n) refuses. oldestAt is epoch ms or null. */
export async function scanQueue(
  token,
  fetchFn,
  { cursor = 0, canFetch } = {},
  pool = POOLS.nos,
) {
  const all = await listRepos(token, fetchFn);
  const n = all.length;
  const start = n > 0 ? ((cursor % n) + n) % n : 0;
  const repos = [];
  for (let i = 0; i < n; i += 1) {
    const r = await scanRepo(
      token,
      all[(start + i) % n],
      fetchFn,
      canFetch,
      pool,
    );
    if (!r) break;
    repos.push(r);
  }
  return { all, repos, nextCursor: n > 0 ? (start + repos.length) % n : 0 };
}

/** Minutes the oldest queued mimolette job has waited, all repos, no budget gate. Tests and diagnostics only. */
export async function oldestQueuedMinutes(token, now, fetchFn) {
  const { repos } = await scanQueue(token, fetchFn);
  const times = repos.map((r) => r.oldestAt).filter((t) => t !== null);
  return times.length > 0 ? (now - Math.min(...times)) / 60000 : null;
}

export async function getRun(token, repo, runId, fetchFn) {
  return call(
    token,
    "GET",
    `/repos/${repo}/actions/runs/${runId}`,
    "run",
    fetchFn,
  );
}

export async function cancelRun(token, repo, runId, fetchFn) {
  await call(
    token,
    "POST",
    `/repos/${repo}/actions/runs/${runId}/cancel`,
    "cancel",
    fetchFn,
  );
}

export async function rerunFailed(token, repo, runId, fetchFn) {
  await call(
    token,
    "POST",
    `/repos/${repo}/actions/runs/${runId}/rerun-failed-jobs`,
    "rerun",
    fetchFn,
  );
}
