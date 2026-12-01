// Alert rules v2 (2026-12-01): the W-BLIND split, old KV state, and the acceptance replays through runTick.
import { test } from "node:test";
import assert from "node:assert/strict";
import { pkcs8Pem, GH, NOW } from "./fakes.js";
import {
  NTFY,
  VAR,
  RUNNERS,
  world,
  setup,
  st,
  stateOf,
  idle,
} from "./world.js";
import { POOLS } from "../src/pools.js";

const M = POOLS.nos.messages;
const MIN = 60000;
const HOUR = 60 * MIN;
const sends = (s) => s.f.calls.filter((c) => c.key === NTFY);
const bodies = (s) => sends(s).map((c) => c.init.body);

// W-BLIND split: the 6th skipped tick's error picks the text.
async function blindAfter(answer, kv = {}) {
  const routes = world({ extra: { [RUNNERS]: answer } });
  const s = setup(routes, {
    state: st(),
    skips: JSON.stringify({ count: 5, notified: false }),
    ...kv,
  });
  await s.tick();
  assert.deepEqual(s.f.unexpected, []);
  return bodies(s);
}

test("blind_key_on_permission_403", async () => {
  const got = await blindAfter({
    status: 403,
    json: { message: "Resource not accessible by integration" },
  });
  assert.deepEqual(got, [M.blindKey]);
});

test("blind_key_on_401_at_mint", async () => {
  const { pem } = await pkcs8Pem();
  const s = setup(
    world({
      extra: {
        [`POST ${GH}/app/installations/77/access_tokens`]: {
          status: 401,
          json: { message: "Bad credentials" },
        },
      },
    }),
    {
      token: "",
      state: st(),
      skips: JSON.stringify({ count: 5, notified: false }),
    },
    { APP_KEY_PKCS8: pem },
  );
  await s.tick();
  assert.deepEqual(bodies(s), [M.blindKey]);
  assert.equal(sends(s)[0].init.headers.Click, POOLS.nos.links.blindKey);
});

test("blind_other_on_primary_rate_limit_403", async () => {
  const got = await blindAfter({
    status: 403,
    headers: { "x-ratelimit-remaining": "0" },
    json: { message: "API rate limit exceeded" },
  });
  assert.deepEqual(got, [M.blindOther]);
});

test("blind_other_on_403_with_retry_after", async () => {
  const got = await blindAfter({
    status: 403,
    headers: { "retry-after": "60" },
  });
  assert.deepEqual(got, [M.blindOther]);
});

test("blind_other_on_secondary_rate_limit_message", async () => {
  const got = await blindAfter({
    status: 403,
    json: { message: "You have exceeded a secondary rate limit." },
  });
  assert.deepEqual(got, [M.blindOther]);
});

test("blind_other_on_429_and_5xx_and_network", async () => {
  assert.deepEqual(await blindAfter({ status: 429 }), [M.blindOther]);
  assert.deepEqual(await blindAfter({ status: 503 }), [M.blindOther]);
  const thrown = () => {
    throw new TypeError("network");
  };
  assert.deepEqual(await blindAfter(thrown), [M.blindOther]);
});

test("blind_not_before_6_skips", async () => {
  const routes = world({ extra: { [RUNNERS]: { status: 403 } } });
  const s = setup(routes, { state: st() });
  for (let i = 0; i < 5; i += 1) await s.tick(NOW + i * 10 * MIN);
  assert.deepEqual(bodies(s), []);
  await s.tick(NOW + 50 * MIN);
  assert.deepEqual(bodies(s), [M.blindKey]);
});

// Old state: what the deployed (main) Worker wrote. No switches, flapPagedAt, fallbackSince or fallbackPaged.
const mainState = (over = {}) =>
  JSON.stringify({
    lastVar: "mimolette",
    misses: 0,
    goods: 0,
    busyNames: [],
    sameBusyTicks: 0,
    flaps: 0,
    healthyStreak: 0,
    cursor: 0,
    repoOldest: {},
    downSweepLeft: 0,
    ...over,
  });

test("old_state_mid_failover_recovers_with_no_push", async () => {
  const s = setup(world({ varValue: "ubuntu-latest" }), {
    state: mainState({ lastVar: "ubuntu-latest", goods: 1, flaps: 1 }),
  });
  await s.tick();
  assert.equal(stateOf(s.store).lastVar, "mimolette");
  assert.deepEqual(bodies(s), []);
});

test("old_state_mid_failover_starts_long_timer_at_deploy", async () => {
  const s = setup(world({ varValue: "ubuntu-latest", runners: [] }), {
    state: mainState({ lastVar: "ubuntu-latest", flaps: 3 }),
  });
  for (let t = 0; t < 4 * HOUR; t += 10 * MIN) await s.tick(NOW + t);
  assert.deepEqual(bodies(s), []);
  await s.tick(NOW + 4 * HOUR);
  assert.deepEqual(bodies(s), [M.long]);
});

test("old_state_high_flaps_does_not_seed_flap_page", async () => {
  const s = setup(world({ runners: [] }), {
    state: mainState({ misses: 1, flaps: 5 }),
  });
  await s.tick();
  assert.equal(stateOf(s.store).lastVar, "ubuntu-latest");
  assert.deepEqual(stateOf(s.store).switches, [NOW]);
  assert.deepEqual(bodies(s), []);
});

// Old skips: main paged at 3 skips. That page opened the incident: no second page at 6; recovery closes it.
test("old_skips_already_paged_get_no_second_page", async () => {
  const routes = world({ extra: { [RUNNERS]: { status: 502 } } });
  const s = setup(routes, {
    state: mainState(),
    skips: JSON.stringify({ count: 3, notified: true }),
  });
  for (let i = 0; i < 4; i += 1) await s.tick();
  assert.deepEqual(bodies(s), []);
  routes[RUNNERS] = { json: { runners: idle } };
  await s.tick();
  assert.deepEqual(bodies(s), [M.fixed]);
});

test("old_skips_not_paged_page_at_6", async () => {
  const routes = world({ extra: { [RUNNERS]: { status: 502 } } });
  const s = setup(routes, {
    state: mainState(),
    skips: JSON.stringify({ count: 4, notified: false }),
  });
  await s.tick();
  assert.deepEqual(bodies(s), []);
  await s.tick();
  assert.deepEqual(bodies(s), [M.blindOther]);
});

test("corrupt_switches_load_as_empty", async () => {
  const s = setup(world({ runners: [] }), {
    state: st({ misses: 1, switches: "x", flapPagedAt: "y" }),
  });
  await s.tick();
  assert.deepEqual(stateOf(s.store).switches, [NOW]);
  assert.equal(stateOf(s.store).flapPagedAt, null);
});

test("flap_unsent_page_is_retried_next_tick", async () => {
  const routes = world({
    runners: [],
    extra: { [NTFY]: { status: 522 } },
  });
  const s = setup(routes, {
    state: st({ misses: 1, switches: [NOW - 2 * HOUR, NOW - HOUR] }),
  });
  await s.tick();
  assert.equal(sends(s).length, 3);
  assert.equal(stateOf(s.store).flapPagedAt, null);
  routes[NTFY] = { status: 200 };
  s.f.calls.length = 0;
  await s.tick(NOW + 10 * MIN);
  assert.deepEqual(bodies(s), [M.flap]);
  assert.equal(stateOf(s.store).flapPagedAt, NOW + 10 * MIN);
});

// Acceptance replays: a live world where the variable follows the Worker's writes and the runners follow a schedule.
function replay(downAt) {
  let v = "mimolette";
  const routes = world({
    extra: {
      [`GET ${VAR}`]: () => ({ json: { name: "NOS_RUNNER", value: v } }),
      [`PATCH ${VAR}`]: (init) => {
        v = JSON.parse(init.body).value;
        return { status: 204 };
      },
    },
  });
  let now = NOW;
  routes[RUNNERS] = () => ({ json: { runners: downAt(now) ? [] : idle } });
  const s = setup(routes, { state: st() });
  return {
    s,
    setVar: (x) => {
      v = x;
    },
    get var() {
      return v;
    },
    async run(from, to, step = 10 * MIN) {
      for (let t = from; t < to; t += step) {
        now = NOW + t;
        await s.tick(now);
      }
    },
  };
}
const within = (t, ranges) => ranges.some(([a, b]) => t >= a && t < b);

test("replay_short_failover_sends_zero_pushes", async () => {
  // Unhealthy for two ticks (switch on the second), healthy again, back on the self-hosted label inside 30 minutes.
  const r = replay((t) => within(t - NOW, [[HOUR, HOUR + 20 * MIN]]));
  await r.run(0, HOUR + 20 * MIN);
  assert.equal(r.var, "ubuntu-latest");
  // Switched at 1:10; good ticks at 1:20 and 1:30 switch back.
  await r.run(HOUR + 20 * MIN, HOUR + 40 * MIN);
  assert.equal(r.var, "mimolette");
  assert.deepEqual(stateOf(r.s.store).switches, [NOW + HOUR + 10 * MIN]);
  await r.run(HOUR + 40 * MIN, 3 * HOUR);
  assert.deepEqual(r.s.f.unexpected, []);
  assert.deepEqual(bodies(r.s), []);
});

test("replay_three_cycles_in_24h_send_one_flap", async () => {
  // Three short outages 4 hours apart; the second is switched by hand (an external writer), not by the Worker.
  const outages = [
    [HOUR, HOUR + 20 * MIN],
    [5 * HOUR, 5 * HOUR + 20 * MIN],
    [9 * HOUR, 9 * HOUR + 20 * MIN],
  ];
  const r = replay((t) => within(t - NOW, outages));
  await r.run(0, 5 * HOUR);
  r.setVar("ubuntu-latest");
  await r.run(5 * HOUR, 9 * HOUR);
  await r.run(9 * HOUR, 23 * HOUR);
  assert.deepEqual(r.s.f.unexpected, []);
  assert.equal(r.var, "mimolette");
  assert.equal(stateOf(r.s.store).switches.length, 3);
  assert.deepEqual(bodies(r.s), [M.flap]);
  assert.equal(sends(r.s)[0].init.headers.Priority, "4");
  assert.equal(sends(r.s)[0].init.headers.Click, POOLS.nos.links.flap);
});

test("replay_four_hour_outage_sends_one_long_then_one_fixed", async () => {
  const r = replay((t) => within(t - NOW, [[HOUR, 6 * HOUR]]));
  await r.run(0, 6 * HOUR);
  assert.deepEqual(bodies(r.s), [M.long]);
  await r.run(6 * HOUR, 9 * HOUR);
  assert.deepEqual(r.s.f.unexpected, []);
  assert.equal(r.var, "mimolette");
  assert.deepEqual(bodies(r.s), [M.long, M.fixed]);
  assert.deepEqual(
    sends(r.s).map((c) => c.init.headers.Priority),
    ["4", "2"],
  );
});
