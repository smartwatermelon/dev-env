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

// Alert policy 2026-11-30: ntfy priority per class (Q1), and the class of each message kind.
export const PRIORITY = { page: 4, quiet: 2 };
export const ALERT_CLASS = {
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
};

// NOS texts are the live alert texts, byte for byte; the pools and index tests pin them.
const NOS_MESSAGES = {
  down: () =>
    "NOS runner down: NOS_RUNNER set to ubuntu-latest; stuck runs cancelled for re-run.",
  recovered: () => "NOS runner recovered: NOS_RUNNER set to mimolette.",
  online: () => "NOS runner online: NOS_RUNNER was unset, now mimolette.",
  held: (v) =>
    `NOS runner held: NOS_RUNNER=${v}; the watchdog leaves it alone.`,
  skip: (cls) =>
    `watchdog skipping: ${cls}. The variable is left alone. Check the watchdog App secrets and GitHub status.`,
  ok: "watchdog ok: ticks are running again.",
  drill: "NOS runner drill: watchdog alert path. No action needed.",
  stuck: () =>
    "NOS runner still on ubuntu-latest after 4 hours: NOS_RUNNER has not gone back to mimolette. Check the runner on MIMOLETTE.",
  writeFailed: (cls) =>
    `NOS runner down, and the watchdog could not set NOS_RUNNER to ubuntu-latest: ${cls}. Set NOS_RUNNER to ubuntu-latest by hand and check the watchdog App.`,
  drillPage: "NOS runner drill: watchdog page path. No action needed.",
};

const MACOS_MESSAGES = {
  down: () =>
    "macOS runner: down. SWM_MACOS_RUNNER set to macos-latest; stuck runs cancelled for re-run.",
  recovered: () =>
    "macOS runner: recovered. SWM_MACOS_RUNNER set to mimolette-macos.",
  online: () =>
    "macOS runner: online. SWM_MACOS_RUNNER was unset, now mimolette-macos.",
  held: (v) =>
    `macOS runner: held. SWM_MACOS_RUNNER=${v}; the watchdog leaves it alone.`,
  skip: (cls) =>
    `macOS runner: watchdog skipping: ${cls}. The variable is left alone. Check the watchdog App secrets and GitHub status.`,
  ok: "macOS runner: watchdog ok: ticks are running again.",
  drill: "macOS runner: drill of the watchdog alert path. No action needed.",
  stuck: () =>
    "macOS runner: still on macos-latest after 4 hours: SWM_MACOS_RUNNER has not gone back to mimolette-macos. Check the runner on MIMOLETTE.",
  writeFailed: (cls) =>
    `macOS runner: down, and the watchdog could not set SWM_MACOS_RUNNER to macos-latest: ${cls}. Set SWM_MACOS_RUNNER to macos-latest by hand and check the watchdog App.`,
  drillPage: "macOS runner: drill of the watchdog page path. No action needed.",
};

export const POOLS = {
  nos: {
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
    rerunLost: false,
    messages: NOS_MESSAGES,
  },
  swmMacos: {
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
    rerunLost: true,
    // Optional: with any App secret missing the tick goes quiet. NOS is not optional, so a lost secret stays loud.
    optional: true,
    messages: MACOS_MESSAGES,
  },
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
