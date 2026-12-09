// Runner pools the watchdog manages. Each pool has its own cron in wrangler.toml; scheduled() picks the pool by cron.

export const APPS = {
  nos: {
    idKey: "APP_ID",
    installKey: "INSTALLATION_ID",
    keyKey: "APP_KEY_PKCS8",
  },
  swm: {
    idKey: "SWM_APP_ID",
    installKey: "SWM_INSTALLATION_ID",
    keyKey: "SWM_APP_KEY_PKCS8",
  },
};

// Alert rules v2 (2026-12-01): ntfy priority per class. "none" kinds were removed (v2 "Removed"): logged, never sent.
export const PRIORITY = { page: 4, quiet: 2 };
export const ALERT_CLASS = {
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
};

export const RUNBOOK_BASE =
  "https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/";

// Texts from the v2 alert table, word for word, built from the pool's name, variable and fallback.
function messages(p) {
  const owner = `The ${p.name}' watchdog has not worked for 1 hour`;
  return {
    blocked: `${p.name} are down and the switch to GitHub-hosted runners failed, so jobs are stuck. On the page this opens, set ${p.variable} to ${p.fallback}.`,
    long: `${p.name} have been off for 4 hours; jobs run on GitHub-hosted runners. Open the runner log on MIMOLETTE to find the cause.`,
    flap: `${p.name} went down 3 times in 24 hours; jobs moved to GitHub-hosted runners each time. Open the runner log on MIMOLETTE to find the repeating cause.`,
    blindKey: `${owner}: GitHub refused its key. It cannot move jobs if the runners fail. Check its GitHub App and key.`,
    blindOther: `${owner}: GitHub or the network did not answer. It cannot move jobs if the runners fail. Check githubstatus.com.`,
    fixed: `${p.name}: fixed. The problem in the last page has cleared.`,
    drill: `${p.name} drill: watchdog alert path. No action needed.`,
    drillPage: `${p.name} drill: watchdog page path. No action needed.`,
  };
}

// Click link per page kind (A6). Fixed notices and drills carry none.
function links(p) {
  const doc = (k) => `${RUNBOOK_BASE}${p.runbook}#${p.anchors[k]}`;
  return {
    blocked: `https://github.com/organizations/${p.org}/settings/variables/actions`,
    long: doc("long"),
    flap: doc("flap"),
    blindKey: doc("blindKey"),
    blindOther: doc("blindOther"),
  };
}

function pool(p) {
  return { ...p, messages: messages(p), links: links(p) };
}

// Strides (#333): repos a quiet tick that mints scans, minus 1. It spends 10 calls first; a repo needs 5 free, costs 2.
export const POOLS = {
  nos: pool({
    id: "nos",
    alertName: "nos",
    app: "nos",
    org: "nightowlstudiollc",
    variable: "NOS_RUNNER",
    label: "mimolette",
    fallback: "ubuntu-latest",
    visibility: "private",
    prefix: "",
    cron: "*/10 * * * *",
    // Reserve 4: a repo starts while used <= 31, at 10, 12, ... 30. 11 repos.
    scanStride: 10,
    rerunLost: false,
    name: "NOS Linux runners",
    runbook: "nos-runner.md",
    anchors: {
      long: "9-logs",
      flap: "9-logs",
      blindKey: "1-the-two-github-apps",
      blindOther: "8-alerts",
    },
  }),
  swmMacos: pool({
    id: "swm-macos",
    alertName: "macos",
    app: "swm",
    org: "smartwatermelon",
    variable: "SWM_MACOS_RUNNER",
    label: "mimolette-macos",
    fallback: "macos-latest",
    visibility: "all",
    prefix: "swm-macos:",
    cron: "5,15,25,35,45,55 * * * *",
    // Reserve 4 + 6 (lost phase): a repo starts while used <= 25, at 10, 12, ... 24. 8 repos.
    scanStride: 7,
    // The scan ends at 26; with no state put, lists start at 27, 28, ... 35. 9 lists.
    lostStride: 8,
    rerunLost: true,
    // Optional: with any App secret missing the tick goes quiet. NOS is not optional, so a lost secret stays loud.
    optional: true,
    name: "SWM macOS runners",
    runbook: "swm-macos-runner.md",
    anchors: {
      long: "7-alerts-and-logs",
      flap: "7-alerts-and-logs",
      blindKey: "10-the-watchdog-app",
      blindOther: "7-alerts-and-logs",
    },
  }),
};

/** Pool for a cron string. A missing cron is NOS (manual invocation); an unknown cron is null. */
export function poolForCron(cron) {
  if (cron === undefined || cron === null) return POOLS.nos;
  return Object.values(POOLS).find((p) => p.cron === cron) ?? null;
}

/** The pool's App credentials as {APP_ID, INSTALLATION_ID, APP_KEY_PKCS8}, or null unless all three are non-empty. */
export function appEnv(env, pool) {
  const a = APPS[pool.app];
  const out = {
    APP_ID: env[a.idKey],
    INSTALLATION_ID: env[a.installKey],
    APP_KEY_PKCS8: env[a.keyKey],
  };
  return Object.values(out).every((v) => typeof v === "string" && v !== "")
    ? out
    : null;
}
