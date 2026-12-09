// ntfy delivery from the Worker: token header, retries on 5xx and network errors, budget.
import { test } from "node:test";
import assert from "node:assert/strict";
import { NTFY, VAR, world, setup, st, stateOf, subrequests } from "./world.js";
import { NOW } from "./fakes.js";
import { CAP } from "../src/index.js";
import { POOLS } from "../src/pools.js";

// A pool on the fallback for 4 hours: the tick sends the W-LONG page.
const downWorld = (ntfy) =>
  world({
    varValue: "ubuntu-latest",
    runners: [],
    repos: { a: [{ id: 11, age: 30 }] },
    inProgress: { a: [] },
    extra: { [NTFY]: ntfy },
  });
const longState = () =>
  st({ lastVar: "ubuntu-latest", fallbackSince: NOW - 4 * 3600000 });
const sends = (s) => s.f.calls.filter((c) => c.key === NTFY);
// Answers in order, then the last one again.
const sequence = (...answers) => {
  let i = 0;
  return () => {
    const a = answers[Math.min(i, answers.length - 1)];
    i += 1;
    if (a === "throw") throw new TypeError("network");
    return { status: a };
  };
};

test("ntfy_sends_token_header", async () => {
  const s = setup(
    downWorld({ status: 200 }),
    { state: longState() },
    { NTFY_TOKEN: "tk_secret" },
  );
  await s.tick();
  assert.deepEqual(s.f.unexpected, []);
  assert.equal(sends(s).length, 1);
  assert.equal(sends(s)[0].init.headers.Authorization, "Bearer tk_secret");
});

test("ntfy_without_token_sends_no_auth_header", async () => {
  const s = setup(downWorld({ status: 200 }), { state: longState() });
  await s.tick();
  assert.equal(sends(s).length, 1);
  assert.equal(sends(s)[0].init.headers.Authorization, undefined);
});

test("ntfy_retries_5xx_and_network_errors", async () => {
  const s = setup(downWorld(sequence(522, "throw", 200)), {
    state: longState(),
  });
  await s.tick();
  assert.deepEqual(s.f.unexpected, []);
  assert.equal(sends(s).length, 3);
  assert.equal(stateOf(s.store).lastVar, "ubuntu-latest");
});

test("ntfy_gives_up_after_three_tries", async () => {
  const s = setup(downWorld({ status: 522 }), { state: longState() });
  await s.tick();
  assert.equal(sends(s).length, 3);
});

test("ntfy_does_not_retry_4xx", async () => {
  const s = setup(downWorld({ status: 429 }), { state: longState() });
  await s.tick();
  assert.equal(sends(s).length, 1);
});

test("ntfy_skip_alert_retried_and_marked_sent", async () => {
  const s = setup(
    world({
      extra: {
        [`GET https://api.github.com/orgs/nightowlstudiollc/actions/runners?per_page=100`]:
          { status: 502 },
        [NTFY]: sequence(522, 200),
      },
    }),
    { state: st({}), skips: JSON.stringify({ count: 5, notified: false }) },
  );
  await s.tick();
  assert.equal(sends(s).length, 2);
  assert.deepEqual(JSON.parse(s.store.map.get("skips")), {
    count: 6,
    notified: true,
    scanPos: 0,
  });
});

test("ntfy_retries_stay_within_cap", async () => {
  const repos = Object.fromEntries(
    Array.from({ length: 10 }, (_, r) => [
      `r${r}`,
      Array.from({ length: 5 }, (_, k) => ({ id: r * 10 + k + 1, age: 30 })),
    ]),
  );
  const s = setup(
    world({
      runners: [],
      repos,
      inProgress: Object.fromEntries(Object.keys(repos).map((r) => [r, []])),
      varValue: "ubuntu-latest",
      extra: { [NTFY]: { status: 522 } },
    }),
    { state: longState() },
  );
  await s.tick();
  assert.deepEqual(s.f.unexpected, []);
  assert.ok(subrequests(s) <= CAP, `subrequests ${subrequests(s)}`);
  assert.equal(stateOf(s.store).lastVar, "ubuntu-latest");
});

// Alert policy: every send carries an explicit ntfy priority (Q1) and logs its class (R7).
const prio = (s) => sends(s).map((c) => c.init.headers.Priority);

test("ntfy_long_is_page_priority_4_with_link", async () => {
  const s = setup(downWorld({ status: 200 }), { state: longState() });
  await s.tick();
  assert.deepEqual(prio(s), ["4"]);
  const h = sends(s)[0].init.headers;
  assert.equal(h["Content-Type"], "text/plain");
  assert.equal(h.Click, POOLS.nos.links.long);
  assert.equal(sends(s)[0].init.body, POOLS.nos.messages.long);
});

test("ntfy_retries_keep_priority_and_link", async () => {
  const s = setup(downWorld(sequence(522, 200)), { state: longState() });
  await s.tick();
  assert.deepEqual(prio(s), ["4", "4"]);
  for (const c of sends(s))
    assert.equal(c.init.headers.Click, POOLS.nos.links.long);
});

// A1: failover itself sends nothing; the class is logged.
test("ntfy_failover_sends_nothing_and_logs_class_none", async (t) => {
  const lines = [];
  t.mock.method(console, "log", (m) => lines.push(String(m)));
  const s = setup(
    world({ runners: [], repos: { a: [] }, inProgress: { a: [] } }),
    { state: st({ misses: 1 }) },
  );
  await s.tick();
  assert.equal(sends(s).length, 0);
  assert.equal(stateOf(s.store).lastVar, "ubuntu-latest");
  assert.ok(s.f.calls.some((c) => c.key === `PATCH ${VAR}`));
  assert.ok(
    lines.includes("ALERT class=none pool=nos kind=down"),
    lines.join("\n"),
  );
});

test("ntfy_skip_page_is_priority_4", async () => {
  const s = setup(
    world({
      extra: {
        [`GET https://api.github.com/orgs/nightowlstudiollc/actions/runners?per_page=100`]:
          { status: 502 },
      },
    }),
    { state: st({}), skips: JSON.stringify({ count: 5, notified: false }) },
  );
  await s.tick();
  assert.deepEqual(prio(s), ["4"]);
  assert.equal(sends(s)[0].init.body, POOLS.nos.messages.blindOther);
  assert.equal(sends(s)[0].init.headers.Click, POOLS.nos.links.blindOther);
});

test("ntfy_ok_close_is_quiet", async () => {
  const s = setup(world(), {
    state: st({}),
    skips: JSON.stringify({ count: 3, notified: true }),
  });
  await s.tick();
  assert.deepEqual(prio(s), ["2"]);
  assert.equal(sends(s)[0].init.body, POOLS.nos.messages.fixed);
  assert.equal(sends(s)[0].init.headers.Click, undefined);
});

test("ntfy_logs_alert_class_without_secrets", async (t) => {
  const lines = [];
  t.mock.method(console, "log", (m) => lines.push(String(m)));
  const s = setup(
    downWorld({ status: 200 }),
    { state: longState() },
    { NTFY_TOKEN: "tk_secret" },
  );
  await s.tick();
  assert.ok(
    lines.includes("ALERT class=page pool=nos kind=long"),
    lines.join("\n"),
  );
  for (const l of lines) {
    assert.ok(!l.includes("tk_secret") && !l.includes("topic-secret"), l);
  }
});
