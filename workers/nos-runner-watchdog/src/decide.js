export const HUNG_TICKS = 3;
export const QUEUE_LIMIT_MINUTES = 20;
export const RECOVERY_BACKOFF_CAP = 3;
export const STABLE_TICKS = 6;
// W-LONG: a pool still on the fallback this long after it first read it pages once.
export const FALLBACK_PAGE_MS = 4 * 3600000;
// W-FLAP: the FLAP_SWITCHES-th switch to the fallback inside FLAP_WINDOW_MS pages, at most once per window.
export const FLAP_SWITCHES = 3;
export const FLAP_WINDOW_MS = 24 * 3600000;
// Misses that fail the pool over.
export const DOWN_MISSES = 2;
// Counters stop at the largest value any comparison reads (#333), so a quiet tick saves the same state.
const upTo = (x, cap) => Math.min(x + 1, cap);
// Goods a recovery needs. Flaps only grow on a failover, which zeroes goods, so a cap at today's need is safe.
const needGoodsFor = (flaps) =>
  flaps >= 1 ? 2 * 2 ** Math.min(flaps - 1, RECOVERY_BACKOFF_CAP) : 2;

const FALLBACK = "ubuntu-latest";
const SELF_HOSTED = "mimolette";

/**
 * @typedef {{lastVar: string|null, misses: number, goods: number,
 *   busyNames?: string[], sameBusyTicks?: number, flaps?: number,
 *   healthyStreak?: number, fallbackSince?: number|null,
 *   fallbackPaged?: boolean, switches?: number[],
 *   flapPagedAt?: number|null}} State
 */

/**
 * Observed: online runners only; now (ms) drives the W-LONG and W-FLAP timers.
 * @typedef {{varValue: string|null, runners: {name: string, busy: boolean}[],
 *   oldestQueuedMinutes: number|null, now?: number}} Observed
 */

/** @typedef {{lastVar: string, misses: number, goods: number,
 *   busyNames: string[], sameBusyTicks: number, flaps: number,
 *   healthyStreak: number, fallbackSince: number|null,
 *   fallbackPaged: boolean, switches: number[],
 *   flapPagedAt: number|null}} Next */

/** notify is the transition (logged only); page is the page to send; fixed closes a W-LONG page.
 * @typedef {{next: Next, setVar: string|null, notify: 'down'|'recovered'|'online'|'held'|null,
 *   page: 'long'|'flap'|null, fixed: boolean, rerunStuck: boolean}} Decision */

/**
 * Pure decision for one watchdog tick.
 * @param {State} prev state saved by the previous tick
 * @param {Observed} observed what this tick saw
 * @param {{selfHosted: string, fallback: string}} [labels] the pool's labels; defaults to NOS
 * @returns {Decision}
 */
export function decide(
  prev,
  observed,
  labels = { selfHosted: SELF_HOSTED, fallback: FALLBACK },
) {
  const { selfHosted, fallback } = labels;
  const unset = !observed.varValue;
  const current = unset ? fallback : observed.varValue;
  const external = prev.lastVar !== null && current !== prev.lastVar;
  let misses = external ? 0 : (prev.misses ?? 0);
  let goods = external ? 0 : (prev.goods ?? 0);
  let flaps = prev.flaps ?? 0;
  let healthyStreak = prev.healthyStreak ?? 0;
  const prevNames = prev.busyNames ?? [];

  const { runners, oldestQueuedMinutes } = observed;
  const queued = oldestQueuedMinutes !== null;
  const busyNames = runners
    .filter((r) => r.busy)
    .map((r) => r.name)
    .sort();
  const allBusy = runners.length > 0 && busyNames.length === runners.length;
  const sameNames =
    busyNames.length === prevNames.length &&
    busyNames.every((n, i) => n === prevNames[i]);
  const sameBusyTicks =
    queued && allBusy && sameNames
      ? upTo(prev.sameBusyTicks ?? 0, HUNG_TICKS)
      : 0;

  if (current !== selfHosted && current !== fallback) {
    // Manual hold: leave the variable alone, alert once per new value.
    return {
      next: {
        lastVar: current,
        misses: 0,
        goods: 0,
        busyNames,
        sameBusyTicks: 0,
        flaps,
        healthyStreak: 0,
        fallbackSince: null,
        fallbackPaged: false,
        ...flapState(prev, observed.now, false, false),
      },
      setVar: null,
      notify: prev.lastVar !== current ? "held" : null,
      page: null,
      fixed: false,
      rerunStuck: false,
    };
  }

  if (current !== selfHosted) healthyStreak = 0;

  const unhealthy =
    runners.length === 0 ||
    (queued &&
      oldestQueuedMinutes > QUEUE_LIMIT_MINUTES &&
      runners.some((r) => !r.busy)) ||
    sameBusyTicks >= HUNG_TICKS;

  if (unhealthy) {
    misses = upTo(misses, DOWN_MISSES);
    goods = 0;
    healthyStreak = 0;
  } else if (current === fallback && allBusy) {
    // Neutral: the supervisor keeps idle slots, so all-busy is not recovery.
  } else {
    misses = 0;
    // The streak only clears flaps, and every failover starts it at 0, so with no flaps it is not counted (#333).
    if (current === selfHosted && flaps >= 1) {
      healthyStreak = upTo(healthyStreak, STABLE_TICKS);
    }
    if (healthyStreak >= STABLE_TICKS) flaps = 0;
    goods = Math.min(goods + 1, needGoodsFor(flaps));
  }

  const needGoods = needGoodsFor(flaps);
  let setVar = null;
  let notify = null;
  let rerunStuck = false;
  if (unhealthy && misses >= DOWN_MISSES && current === selfHosted) {
    setVar = fallback;
    notify = "down";
    rerunStuck = true;
    flaps += 1;
  } else if (!unhealthy && goods >= needGoods && current === fallback) {
    setVar = selfHosted;
    notify = unset ? "online" : "recovered";
  }
  if (setVar) {
    misses = 0;
    goods = 0;
  }
  const lastVar = setVar ?? current;
  const timer = fallbackTimer(
    prev,
    lastVar,
    fallback,
    observed.now,
    setVar !== null,
  );
  // Any writer: the Worker's own failover, or the variable seen moved from the self-hosted label to the fallback.
  const switched =
    setVar === fallback ||
    (prev.lastVar === selfHosted && current === fallback && setVar === null);
  const flap = flapState(prev, observed.now, switched, !timer.page);
  let page = null;
  if (timer.page) page = "long";
  else if (flap.page) page = "flap";
  // W-OK: the pool is back on the self-hosted label after a W-LONG page, by the Worker or by hand.
  const fixed =
    prev.lastVar === fallback &&
    prev.fallbackPaged === true &&
    lastVar === selfHosted;

  return {
    next: {
      lastVar,
      misses,
      goods,
      busyNames,
      sameBusyTicks,
      flaps,
      healthyStreak,
      fallbackSince: timer.fallbackSince,
      fallbackPaged: timer.fallbackPaged,
      switches: flap.switches,
      flapPagedAt: flap.flapPagedAt,
    },
    setVar,
    notify,
    page,
    fixed,
    rerunStuck,
  };
}

// Switch times inside the window. Old state has none, so counting starts at deploy. allow false defers the page a tick.
function flapState(prev, now, switched, allow) {
  const known = Number.isFinite(now);
  const kept = (Array.isArray(prev.switches) ? prev.switches : []).filter(
    (t) => Number.isFinite(t) && (!known || now - t < FLAP_WINDOW_MS),
  );
  const switches = switched && known ? [...kept, now] : kept;
  const last = Number.isFinite(prev.flapPagedAt) ? prev.flapPagedAt : null;
  const recent = last !== null && known && now - last < FLAP_WINDOW_MS;
  const page = allow && known && !recent && switches.length >= FLAP_SWITCHES;
  return {
    switches,
    flapPagedAt: page ? now : recent ? last : null,
    page,
  };
}

// Starts when the pool first reads the fallback, by any writer; a state without fallbackSince starts it now.
function fallbackTimer(prev, lastVar, fallback, now, wrote) {
  if (lastVar !== fallback) {
    return { fallbackSince: null, fallbackPaged: false, page: false };
  }
  // A failover written this tick is always a new incident.
  const carried = !wrote && prev.lastVar === fallback;
  const since =
    carried && Number.isFinite(prev.fallbackSince)
      ? prev.fallbackSince
      : (now ?? null);
  const paged = carried && prev.fallbackPaged === true;
  const page =
    !paged &&
    Number.isFinite(now) &&
    since !== null &&
    now - since >= FALLBACK_PAGE_MS;
  return { fallbackSince: since, fallbackPaged: paged || page, page };
}
