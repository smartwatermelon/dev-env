import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import {
  POOLS,
  ALERT_CLASS,
  PRIORITY,
  poolForCron,
  appEnv,
} from "../src/pools.js";

test("pool_missing_cron_is_nos", () => {
  assert.equal(poolForCron(undefined), POOLS.nos);
});

test("pool_nos_cron_is_nos", () => {
  assert.equal(poolForCron("*/10 * * * *"), POOLS.nos);
});

test("pool_macos_cron_is_macos", () => {
  assert.equal(poolForCron("5,15,25,35,45,55 * * * *"), POOLS.swmMacos);
});

test("pool_unknown_cron_is_null", () => {
  assert.equal(poolForCron("0 * * * *"), null);
});

test("pool_crons_unique", () => {
  const crons = Object.values(POOLS).map((p) => p.cron);
  assert.equal(new Set(crons).size, crons.length);
});

test("pool_nos_messages_unchanged", () => {
  const m = POOLS.nos.messages;
  assert.equal(
    m.down(),
    "NOS runner down: NOS_RUNNER set to ubuntu-latest; stuck runs cancelled for re-run.",
  );
  assert.equal(
    m.recovered(),
    "NOS runner recovered: NOS_RUNNER set to mimolette.",
  );
  assert.equal(
    m.online(),
    "NOS runner online: NOS_RUNNER was unset, now mimolette.",
  );
  assert.equal(
    m.held("x"),
    "NOS runner held: NOS_RUNNER=x; the watchdog leaves it alone.",
  );
  // Changed on purpose by the 2026-11-30 alert policy (R6): a page names the manual step.
  assert.equal(
    m.skip("network"),
    "watchdog skipping: network. The variable is left alone. Check the watchdog App secrets and GitHub status.",
  );
  assert.equal(m.ok, "watchdog ok: ticks are running again.");
  assert.equal(
    m.drill,
    "NOS runner drill: watchdog alert path. No action needed.",
  );
});

test("pool_macos_messages_prefixed", () => {
  const m = POOLS.swmMacos.messages;
  const texts = [
    m.down(),
    m.recovered(),
    m.online(),
    m.held("macos-26"),
    m.skip("network"),
    m.ok,
    m.drill,
    m.drillPage,
    m.stuck(),
    m.writeFailed("network"),
  ];
  for (const t of texts) assert.ok(t.startsWith("macOS runner:"), t);
  assert.equal(
    m.held("macos-26"),
    "macOS runner: held. SWM_MACOS_RUNNER=macos-26; the watchdog leaves it alone.",
  );
  assert.equal(
    m.down(),
    "macOS runner: down. SWM_MACOS_RUNNER set to macos-latest; stuck runs cancelled for re-run.",
  );
});

test("app_env_nos_reads_old_secret_names", () => {
  const env = { APP_ID: "1", INSTALLATION_ID: "2", APP_KEY_PKCS8: "k" };
  assert.deepEqual(appEnv(env, POOLS.nos), env);
});

test("app_env_swm_null_when_any_missing", () => {
  const full = {
    SWM_APP_ID: "1",
    SWM_INSTALLATION_ID: "2",
    SWM_APP_KEY_PKCS8: "k",
  };
  assert.deepEqual(appEnv(full, POOLS.swmMacos), {
    APP_ID: "1",
    INSTALLATION_ID: "2",
    APP_KEY_PKCS8: "k",
  });
  for (const key of Object.keys(full)) {
    const env = { ...full, [key]: "" };
    assert.equal(appEnv(env, POOLS.swmMacos), null, key);
    delete env[key];
    assert.equal(appEnv(env, POOLS.swmMacos), null, key);
  }
});

test("pool_wrangler_crons_match", () => {
  const toml = readFileSync(
    new URL("../wrangler.toml", import.meta.url),
    "utf8",
  );
  const m = toml.match(/^crons\s*=\s*\[([^\]]*)\]/m);
  assert.ok(m, "crons array present");
  const crons = [...m[1].matchAll(/"([^"]*)"/g)].map((x) => x[1]);
  const want = Object.values(POOLS).map((p) => p.cron);
  assert.deepEqual([...crons].sort(), [...want].sort());
});

// Alert policy 2026-11-30: page = 4, quiet = 2 (Q1); W5, X2, X3 page, the rest are quiet.
test("alert_class_table_matches_policy", () => {
  assert.deepEqual(PRIORITY, { page: 4, quiet: 2 });
  assert.deepEqual(ALERT_CLASS, {
    down: "quiet",
    recovered: "quiet",
    online: "quiet",
    held: "quiet",
    ok: "quiet",
    drill: "quiet",
    skip: "page",
    stuck: "page",
    writeFailed: "page",
    drillPage: "page",
  });
});

test("alert_every_pool_message_has_a_class", () => {
  for (const pool of Object.values(POOLS)) {
    assert.deepEqual(
      Object.keys(pool.messages).sort(),
      Object.keys(ALERT_CLASS).sort(),
      pool.id,
    );
  }
});

test("alert_pool_log_names", () => {
  assert.equal(POOLS.nos.alertName, "nos");
  assert.equal(POOLS.swmMacos.alertName, "macos");
});

test("pool_nos_new_page_texts_pinned", () => {
  const m = POOLS.nos.messages;
  assert.equal(
    m.stuck(),
    "NOS runner still on ubuntu-latest after 4 hours: NOS_RUNNER has not gone back to mimolette. Check the runner on MIMOLETTE.",
  );
  assert.equal(
    m.writeFailed("github 5xx (variable)"),
    "NOS runner down, and the watchdog could not set NOS_RUNNER to ubuntu-latest: github 5xx (variable). Set NOS_RUNNER to ubuntu-latest by hand and check the watchdog App.",
  );
  assert.equal(
    m.drillPage,
    "NOS runner drill: watchdog page path. No action needed.",
  );
});

// R6: every page names the manual step, or says no automatic fix is known.
test("alert_pages_name_the_action", () => {
  for (const pool of Object.values(POOLS)) {
    const m = pool.messages;
    for (const t of [m.skip("network"), m.stuck(), m.writeFailed("x")]) {
      assert.match(t, /Check |by hand|no automatic fix known/, t);
    }
  }
});
