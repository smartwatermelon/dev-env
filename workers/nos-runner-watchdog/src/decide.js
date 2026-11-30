export const HUNG_TICKS = 3;
export const QUEUE_LIMIT_MINUTES = 20;
export const RECOVERY_BACKOFF_CAP = 3;
export const STABLE_TICKS = 6;
// X2: a pool still on the fallback this long after it first read it pages once.
export const FALLBACK_PAGE_MS = 4 * 3600000;

const FALLBACK = "ubuntu-latest";
const SELF_HOSTED = "mimolette";

/**
 * @typedef {{lastVar: string|null, misses: number, goods: number,
 *   busyNames?: string[], sameBusyTicks?: number, flaps?: number,
 *   healthyStreak?: number, fallbackSince?: number|null,
 *   fallbackPaged?: boolean}} State
 */

/**
 * Observed: online runners only; now (ms) drives the X2 timer.
 * @typedef {{varValue: string|null, runners: {name: string, busy: boolean}[],
 *   oldestQueuedMinutes: number|null, now?: number}} Observed
 */

/** @typedef {{lastVar: string, misses: number, goods: number,
 *   busyNames: string[], sameBusyTicks: number, flaps: number,
 *   healthyStreak: number, fallbackSince: number|null,
 *   fallbackPaged: boolean}} Next */

/** @typedef {{next: Next, setVar: string|null, notify: 'down'|'recovered'|'online'|'held'|'stuck'|null,
 *   rerunStuck: boolean}} Decision */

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
    queued && allBusy && sameNames ? (prev.sameBusyTicks ?? 0) + 1 : 0;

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
      },
      setVar: null,
      notify: prev.lastVar !== current ? "held" : null,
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
    misses += 1;
    goods = 0;
    healthyStreak = 0;
  } else if (current === fallback && allBusy) {
    // Neutral: the supervisor keeps idle slots, so all-busy is not recovery.
  } else {
    goods += 1;
    misses = 0;
    if (current === selfHosted) healthyStreak += 1;
    if (healthyStreak >= STABLE_TICKS) flaps = 0;
  }

  const needGoods =
    flaps >= 1 ? 2 * 2 ** Math.min(flaps - 1, RECOVERY_BACKOFF_CAP) : 2;
  let setVar = null;
  let notify = null;
  let rerunStuck = false;
  if (unhealthy && misses >= 2 && current === selfHosted) {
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
  if (timer.page) notify = "stuck";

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
    },
    setVar,
    notify,
    rerunStuck,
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
