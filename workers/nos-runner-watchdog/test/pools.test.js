import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import {
  POOLS,
  ALERT_CLASS,
  PRIORITY,
  RUNBOOK_BASE,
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

// Alert rules v2 (2026-12-01): the approved texts, word for word.
test("pool_nos_texts_pinned", () => {
  assert.deepEqual(POOLS.nos.messages, {
    blocked:
      "NOS Linux runners are down and the switch to GitHub-hosted runners failed, so jobs are stuck. On the page this opens, set NOS_RUNNER to ubuntu-latest.",
    long: "NOS Linux runners have been off for 4 hours; jobs run on GitHub-hosted runners. Open the runner log on MIMOLETTE to find the cause.",
    flap: "NOS Linux runners went down 3 times in 24 hours; jobs moved to GitHub-hosted runners each time. Open the runner log on MIMOLETTE to find the repeating cause.",
    blindKey:
      "The NOS Linux runners' watchdog has not worked for 1 hour: GitHub refused its key. It cannot move jobs if the runners fail. Check its GitHub App and key.",
    blindOther:
      "The NOS Linux runners' watchdog has not worked for 1 hour: GitHub or the network did not answer. It cannot move jobs if the runners fail. Check githubstatus.com.",
    fixed:
      "NOS Linux runners: fixed. The problem in the last page has cleared.",
    drill: "NOS Linux runners drill: watchdog alert path. No action needed.",
    drillPage: "NOS Linux runners drill: watchdog page path. No action needed.",
  });
});

test("pool_macos_texts_pinned", () => {
  assert.deepEqual(POOLS.swmMacos.messages, {
    blocked:
      "SWM macOS runners are down and the switch to GitHub-hosted runners failed, so jobs are stuck. On the page this opens, set SWM_MACOS_RUNNER to macos-latest.",
    long: "SWM macOS runners have been off for 4 hours; jobs run on GitHub-hosted runners. Open the runner log on MIMOLETTE to find the cause.",
    flap: "SWM macOS runners went down 3 times in 24 hours; jobs moved to GitHub-hosted runners each time. Open the runner log on MIMOLETTE to find the repeating cause.",
    blindKey:
      "The SWM macOS runners' watchdog has not worked for 1 hour: GitHub refused its key. It cannot move jobs if the runners fail. Check its GitHub App and key.",
    blindOther:
      "The SWM macOS runners' watchdog has not worked for 1 hour: GitHub or the network did not answer. It cannot move jobs if the runners fail. Check githubstatus.com.",
    fixed:
      "SWM macOS runners: fixed. The problem in the last page has cleared.",
    drill: "SWM macOS runners drill: watchdog alert path. No action needed.",
    drillPage: "SWM macOS runners drill: watchdog page path. No action needed.",
  });
});

test("pool_links_pinned", () => {
  const doc =
    "https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/";
  assert.deepEqual(POOLS.nos.links, {
    blocked:
      "https://github.com/organizations/nightowlstudiollc/settings/variables/actions",
    long: `${doc}nos-runner.md#9-logs`,
    flap: `${doc}nos-runner.md#9-logs`,
    blindKey: `${doc}nos-runner.md#1-the-two-github-apps`,
    blindOther: `${doc}nos-runner.md#8-alerts`,
  });
  assert.deepEqual(POOLS.swmMacos.links, {
    blocked:
      "https://github.com/organizations/smartwatermelon/settings/variables/actions",
    long: `${doc}swm-macos-runner.md#7-alerts-and-logs`,
    flap: `${doc}swm-macos-runner.md#7-alerts-and-logs`,
    blindKey: `${doc}swm-macos-runner.md#10-the-watchdog-app`,
    blindOther: `${doc}swm-macos-runner.md#7-alerts-and-logs`,
  });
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

// v2: page = 4, quiet = 2; removed kinds (class none) are logged and never sent.
test("alert_class_table_matches_policy", () => {
  assert.deepEqual(PRIORITY, { page: 4, quiet: 2 });
  assert.deepEqual(ALERT_CLASS, {
    down: "none",
    recovered: "none",
    online: "none",
    held: "none",
    fixed: "quiet",
    drill: "quiet",
    blocked: "page",
    long: "page",
    flap: "page",
    blindKey: "page",
    blindOther: "page",
    drillPage: "page",
  });
});

test("alert_every_sent_kind_has_a_text", () => {
  const sent = Object.keys(ALERT_CLASS).filter(
    (k) => ALERT_CLASS[k] !== "none",
  );
  for (const pool of Object.values(POOLS)) {
    assert.deepEqual(Object.keys(pool.messages).sort(), sent.sort(), pool.id);
  }
});

// A6: every page but the drill carries a link; quiet notices carry none.
test("alert_every_page_has_a_link", () => {
  for (const pool of Object.values(POOLS)) {
    for (const [kind, cls] of Object.entries(ALERT_CLASS)) {
      const want = cls === "page" && kind !== "drillPage";
      assert.equal(Boolean(pool.links[kind]), want, `${pool.id} ${kind}`);
    }
  }
});

// GitHub's heading anchor: lower case, punctuation dropped, spaces to hyphens.
const anchorOf = (h) =>
  h
    .toLowerCase()
    .replace(/[^\p{L}\p{N}\s_-]/gu, "")
    .replace(/ /g, "-");

// A6: each runbook link names a file in this repo and an anchor of one of its headings.
test("alert_runbook_links_resolve", () => {
  let checked = 0;
  for (const pool of Object.values(POOLS)) {
    for (const [kind, url] of Object.entries(pool.links)) {
      if (!url.startsWith(RUNBOOK_BASE)) continue;
      const [file, anchor] = url.slice(RUNBOOK_BASE.length).split("#");
      const text = readFileSync(
        new URL(`../../../docs/runbooks/${file}`, import.meta.url),
        "utf8",
      );
      const anchors = [...text.matchAll(/^#{1,6} +(.+?) *$/gm)].map((m) =>
        anchorOf(m[1]),
      );
      assert.ok(anchors.includes(anchor), `${pool.id} ${kind}: ${url}`);
      checked += 1;
    }
  }
  assert.equal(checked, 8);
});

test("alert_anchor_rule", () => {
  assert.equal(
    anchorOf("5. The TCC Allow, and how a hang shows up"),
    "5-the-tcc-allow-and-how-a-hang-shows-up",
  );
  assert.equal(anchorOf("3a. The updater"), "3a-the-updater");
});

test("alert_pool_log_names", () => {
  assert.equal(POOLS.nos.alertName, "nos");
  assert.equal(POOLS.swmMacos.alertName, "macos");
});
