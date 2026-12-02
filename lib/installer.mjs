// lib/installer.mjs — Universal per-harness installer, uninstaller, and doctor
// for @linuxdynasty/debrief (zero external dependencies).
import { spawnSync } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

export const ALL_HARNESSES = [
  "claude",
  "codex",
  "opencode",
  "agy",
  "muse",
  "cursor",
  "pi",
];

function homeDir() {
  return process.env.HOME || os.homedir();
}

function expandHome(p) {
  return p.replace(/^~(?=\/|$)/, () => homeDir());
}

function xdgDataHome() {
  return process.env.XDG_DATA_HOME || path.join(homeDir(), ".local", "share");
}

function xdgConfigHome() {
  return process.env.XDG_CONFIG_HOME || path.join(homeDir(), ".config");
}

export function debriefDataDir() {
  const override = (process.env.DEBRIEF_DATA_DIR || "").trim();
  if (override) return expandHome(override);
  const app = (process.env.DEBRIEF_APP_NAME || "debrief").trim() || "debrief";
  return path.join(xdgDataHome(), app);
}

export function debriefRuntimeDir() {
  const override = (process.env.DEBRIEF_RUNTIME_DIR || "").trim();
  if (override) return expandHome(override);
  return path.join(xdgDataHome(), "debrief", "runtime");
}

export function skillsDirFor(harness) {
  const h = homeDir();
  switch (harness) {
    case "claude":
      return path.join(h, ".claude", "skills");
    case "codex":
      return path.join(h, ".codex", "skills");
    case "opencode":
      return path.join(xdgConfigHome(), "opencode", "skill");
    case "muse":
      return path.join(h, ".agents", "skills");
    case "cursor":
      return path.join(h, ".cursor", "skills");
    case "agy":
      return path.join(h, ".gemini", "config", "skills");
    case "pi":
      return path.join(h, ".pi", "agent", "skills");
    default:
      throw new Error(`unknown harness: ${harness}`);
  }
}

export function detectHarnesses() {
  const h = homeDir();
  const cfg = xdgConfigHome();
  const probes = {
    claude: [path.join(h, ".claude")],
    codex: [path.join(h, ".codex")],
    opencode: [path.join(cfg, "opencode"), path.join(xdgDataHome(), "opencode")],
    agy: [path.join(h, ".gemini", "config"), path.join(h, ".gemini", "antigravity-cli")],
    muse: [path.join(cfg, "muse"), path.join(h, ".agents")],
    cursor: [path.join(h, ".cursor")],
    pi: [path.join(h, ".pi", "agent"), path.join(h, ".pi", "agent", "sessions")],
  };
  return ALL_HARNESSES.filter((name) =>
    probes[name].some((p) => fs.existsSync(p)),
  );
}

function parseHarnessesArg(raw) {
  const tokens = raw
    .split(",")
    .map((s) => s.trim().toLowerCase())
    .filter(Boolean);
  if (tokens.length === 0) {
    throw new Error("--harness requires at least one harness name");
  }
  const invalid = tokens.filter(
    (t) => t !== "all" && !ALL_HARNESSES.includes(t),
  );
  if (invalid.length > 0) {
    throw new Error(
      `unknown harness(es): ${invalid.join(", ")} (valid: ${ALL_HARNESSES.join(", ")}, all)`,
    );
  }
  if (tokens.includes("all")) return [...ALL_HARNESSES];
  return [...new Set(tokens)];
}

export function isTransientNpxRoot(pkgRoot) {
  const norm = pkgRoot.replace(/\\/g, "/");
  return norm.includes("/_npx/") || norm.includes("/npm-cache/");
}

export function readPackageVersion(rootDir) {
  try {
    const pkg = JSON.parse(
      fs.readFileSync(path.join(rootDir, "package.json"), "utf8"),
    );
    return typeof pkg?.version === "string" && pkg.version.trim()
      ? pkg.version.trim()
      : null;
  } catch {
    return null;
  }
}

export function compareSemver(a, b) {
  const parse = (v) => {
    const m = /^v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$/.exec(
      String(v || "").trim(),
    );
    if (!m) return null;
    return {
      nums: [Number(m[1]), Number(m[2]), Number(m[3])],
      pre: m[4] ? m[4].split(".") : [],
    };
  };
  const pa = parse(a);
  const pb = parse(b);
  if (!pa || !pb) return null;
  for (let i = 0; i < 3; i += 1) {
    if (pa.nums[i] !== pb.nums[i]) return pa.nums[i] < pb.nums[i] ? -1 : 1;
  }
  if (pa.pre.length === 0 && pb.pre.length === 0) return 0;
  if (pa.pre.length === 0) return 1;
  if (pb.pre.length === 0) return -1;
  const len = Math.max(pa.pre.length, pb.pre.length);
  for (let i = 0; i < len; i += 1) {
    const ia = pa.pre[i];
    const ib = pb.pre[i];
    if (ia === undefined) return -1;
    if (ib === undefined) return 1;
    if (ia === ib) continue;
    const na = /^\d+$/.test(ia) ? Number(ia) : null;
    const nb = /^\d+$/.test(ib) ? Number(ib) : null;
    if (na !== null && nb !== null) return na < nb ? -1 : 1;
    if (na !== null) return -1;
    if (nb !== null) return 1;
    return ia < ib ? -1 : 1;
  }
  return 0;
}

export function staleNpxNotice(pkgRoot) {
  if (!isTransientNpxRoot(pkgRoot)) return null;
  const runtimeRoot = debriefRuntimeDir();
  if (path.resolve(pkgRoot) === path.resolve(runtimeRoot)) return null;
  const runtimePkgPath = path.join(runtimeRoot, "package.json");
  if (!fs.existsSync(runtimePkgPath)) return null;
  const cur = readPackageVersion(pkgRoot);
  const staged = readPackageVersion(runtimeRoot);
  const cmp = compareSemver(cur, staged);
  if (cmp === null) {
    return `running unparseable version (${cur || "missing"}) from npx cache alongside installed runtime (${runtimeRoot}) version (${staged || "missing"}); run 'debrief' or 'npx @linuxdynasty/debrief@latest' instead`;
  }
  if (cmp >= 0) return null;
  return `running v${cur} from a stale npx cache while installed runtime (${runtimeRoot}) is v${staged}; run 'debrief' or 'npx @linuxdynasty/debrief@latest' instead`;
}

const PACKAGE_NAME = "@linuxdynasty/debrief";

function realpathSafe(p) {
  const resolved = path.resolve(p);
  try {
    return fs.realpathSync(resolved);
  } catch {
    // Walk up to the nearest existing ancestor so symlinked prefixes
    // (e.g. /var -> /private/var on macOS) resolve even for dangling targets.
  }
  const tail = [];
  let cur = resolved;
  while (true) {
    const parent = path.dirname(cur);
    if (parent === cur) return resolved;
    tail.push(path.basename(cur));
    cur = parent;
    try {
      const realAncestor = fs.realpathSync(cur);
      return path.join(realAncestor, ...tail.reverse());
    } catch {
      // keep walking up
    }
  }
}

function npxCacheDirs(pkgRoot) {
  const candidates = [];
  for (const rootCandidate of [path.resolve(pkgRoot), realpathSafe(pkgRoot)]) {
    const normRoot = rootCandidate.replace(/\\/g, "/");
    const idx = normRoot.lastIndexOf("/_npx/");
    if (idx !== -1) {
      candidates.push(path.resolve(normRoot.slice(0, idx + 5)));
    }
  }
  for (const envVal of [process.env.NPM_CONFIG_CACHE, process.env.npm_config_cache]) {
    const trimmed = (envVal || "").trim();
    if (trimmed) {
      candidates.push(
        path.join(expandHome(trimmed), "_npx"),
      );
    }
  }
  candidates.push(path.join(homeDir(), ".npm", "_npx"));

  const seen = new Set();
  const existing = [];
  for (const dir of candidates) {
    let resolved;
    try {
      if (!fs.statSync(dir).isDirectory()) continue;
      resolved = realpathSafe(dir);
    } catch {
      continue;
    }
    if (seen.has(resolved)) continue;
    seen.add(resolved);
    existing.push(resolved);
  }
  return existing;
}

export function findStaleNpxSlots(pkgRoot, targetVer) {
  if (!targetVer || compareSemver(targetVer, targetVer) !== 0) return [];
  const resolvedPkgRoot = realpathSafe(pkgRoot);
  const stale = [];
  for (const npxDir of npxCacheDirs(pkgRoot)) {
    let entries;
    try {
      entries = fs.readdirSync(npxDir, { withFileTypes: true });
    } catch {
      continue;
    }
    for (const entry of entries) {
      if (!entry.isDirectory()) continue;
      const slotDir = realpathSafe(path.join(npxDir, entry.name));
      if (
        resolvedPkgRoot === slotDir ||
        resolvedPkgRoot.startsWith(`${slotDir}${path.sep}`)
      ) {
        continue;
      }
      let slotPkg;
      try {
        slotPkg = JSON.parse(
          fs.readFileSync(path.join(slotDir, "package.json"), "utf8"),
        );
      } catch {
        continue;
      }
      if (!slotPkg || typeof slotPkg !== "object" || Array.isArray(slotPkg)) {
        continue;
      }
      const deps = slotPkg.dependencies;
      if (!deps || typeof deps !== "object" || Array.isArray(deps)) continue;
      const depKeys = Object.keys(deps);
      if (depKeys.length !== 1 || depKeys[0] !== PACKAGE_NAME) continue;
      const hasOtherDeps = [
        "devDependencies",
        "optionalDependencies",
        "peerDependencies",
      ].some(
        (k) =>
          slotPkg[k] &&
          typeof slotPkg[k] === "object" &&
          Object.keys(slotPkg[k]).length > 0,
      );
      if (hasOtherDeps) continue;
      const spec = deps[PACKAGE_NAME];
      if (typeof spec !== "string" || spec.startsWith("file:")) continue;

      const slotPkgDir = path.join(
        slotDir,
        "node_modules",
        "@linuxdynasty",
        "debrief",
      );
      const slotVer = readPackageVersion(slotPkgDir);
      if (!slotVer) continue;
      const cmp = compareSemver(slotVer, targetVer);
      if (cmp !== null && cmp < 0) {
        stale.push({ slotDir, version: slotVer });
      }
    }
  }
  return stale;
}

function pruneStaleNpxSlots(pkgRoot, installedVer, dryRun) {
  const stale = findStaleNpxSlots(pkgRoot, installedVer);
  if (stale.length === 0) return;
  if (dryRun) {
    for (const item of stale) {
      process.stdout.write(
        `[dry-run] prune stale npx cache: ${item.slotDir} (v${item.version})\n`,
      );
    }
    return;
  }
  let removed = 0;
  for (const item of stale) {
    try {
      fs.rmSync(item.slotDir, { recursive: true, force: true });
      removed += 1;
    } catch {
      // non-fatal if cache dir is unwritable
    }
  }
  if (removed > 0) {
    process.stdout.write(
      `pruned ${removed} stale npx cache slot(s) for ${PACKAGE_NAME}\n`,
    );
  }
}

function copyTree(src, dst) {
  fs.mkdirSync(dst, { recursive: true });
  for (const entry of fs.readdirSync(src, { withFileTypes: true })) {
    if (entry.name === "__pycache__" || entry.name === ".DS_Store") continue;
    const s = path.join(src, entry.name);
    const d = path.join(dst, entry.name);
    if (entry.isDirectory()) {
      copyTree(s, d);
    } else if (entry.isFile()) {
      fs.copyFileSync(s, d);
      fs.chmodSync(d, fs.statSync(s).mode & 0o777);
    }
  }
}

function isSameSymlinkTarget(binLink, target) {
  let st;
  try {
    st = fs.lstatSync(binLink);
  } catch {
    return false;
  }
  if (!st.isSymbolicLink()) return false;
  let rawTarget;
  try {
    rawTarget = fs.readlinkSync(binLink);
  } catch {
    return false;
  }
  const resolved = path.resolve(path.dirname(binLink), rawTarget);
  const expected = path.resolve(target);
  return resolved === expected || realpathSafe(resolved) === realpathSafe(expected);
}

function linkLocalBin(runtimeRoot, dryRun, pkgRoot = runtimeRoot) {
  const localBin = path.join(homeDir(), ".local", "bin");
  const binLink = path.join(localBin, "debrief");
  const target = path.join(runtimeRoot, "bin", "debrief.mjs");
  const sourceBin = path.join(pkgRoot, "bin", "debrief.mjs");
  if (!fs.existsSync(target) && !(dryRun && fs.existsSync(sourceBin))) return;

  let existing = false;
  try {
    fs.lstatSync(binLink);
    existing = true;
  } catch (err) {
    if (err && err.code !== "ENOENT") return;
  }

  if (existing) {
    const managed =
      isManagedBinTarget(binLink, pkgRoot, runtimeRoot) ||
      isSameSymlinkTarget(binLink, target);
    if (!managed) {
      const prefix = dryRun ? "debrief: [dry-run] warning: " : "debrief: warning: ";
      process.stderr.write(
        `${prefix}skipped CLI link: ${binLink} exists and is not managed by debrief\n`,
      );
      return;
    }
  }

  if (dryRun) {
    process.stdout.write(`[dry-run] link CLI: ${binLink} -> ${target}\n`);
    return;
  }
  try {
    fs.mkdirSync(localBin, { recursive: true });
    if (existing) {
      fs.unlinkSync(binLink);
    }
    fs.symlinkSync(target, binLink);
    process.stdout.write(`linked CLI: ${binLink} -> ${target}\n`);
  } catch {
    // non-fatal if ~/.local/bin is unwritable
  }
}

function isManagedBinTarget(binLink, pkgRoot, runtimeRoot) {
  let st;
  try {
    st = fs.lstatSync(binLink);
  } catch {
    return false;
  }
  if (!st.isSymbolicLink()) return false;
  let rawTarget;
  try {
    rawTarget = fs.readlinkSync(binLink);
  } catch {
    return false;
  }
  const resolvedTarget = path.resolve(path.dirname(binLink), rawTarget);
  const realTarget = realpathSafe(resolvedTarget);
  const targetVariants = new Set([resolvedTarget, realTarget]);

  const managedRoots = [
    runtimeRoot,
    debriefRuntimeDir(),
    path.join(xdgDataHome(), "debrief", "runtime"),
    pkgRoot,
    path.join(debriefDataDir(), "repo"),
  ];
  for (const root of managedRoots) {
    if (!root) continue;
    for (const rootVariant of [path.resolve(root), realpathSafe(root)]) {
      for (const rel of [
        path.join("bin", "debrief.mjs"),
        path.join("scripts", "debrief.sh"),
      ]) {
        const expected = path.join(rootVariant, rel);
        if (targetVariants.has(expected)) return true;
      }
    }
  }
  return false;
}

function unlinkLocalBin(pkgRoot, runtimeRoot, dryRun) {
  const binLink = path.join(homeDir(), ".local", "bin", "debrief");
  if (!isManagedBinTarget(binLink, pkgRoot, runtimeRoot)) return;
  if (dryRun) {
    process.stdout.write(`[dry-run] remove CLI link: ${binLink}\n`);
    return;
  }
  try {
    fs.unlinkSync(binLink);
    process.stdout.write(`removed CLI link: ${binLink}\n`);
  } catch {
    // non-fatal if ~/.local/bin is unwritable
  }
}

function removeManagedRuntime(runtimeRoot, dryRun) {
  const resolvedRuntime = path.resolve(runtimeRoot);
  let st;
  try {
    st = fs.lstatSync(resolvedRuntime);
  } catch {
    return;
  }
  const defaultRuntime = path.resolve(
    path.join(xdgDataHome(), "debrief", "runtime"),
  );
  const isDefault =
    resolvedRuntime === defaultRuntime ||
    realpathSafe(resolvedRuntime) === realpathSafe(defaultRuntime);
  const hasDebriefMarker =
    st.isDirectory() &&
    (fs.existsSync(path.join(resolvedRuntime, "bin", "debrief.mjs")) ||
      fs.existsSync(path.join(resolvedRuntime, "scripts", "debrief.sh")));
  if (!isDefault && !hasDebriefMarker) return;
  if (!isDefault) {
    try {
      fs.lstatSync(path.join(resolvedRuntime, ".git"));
      return;
    } catch {
      // not a git checkout
    }
  }

  if (dryRun) {
    process.stdout.write(`[dry-run] remove runtime: ${resolvedRuntime}\n`);
    return;
  }
  fs.rmSync(resolvedRuntime, { recursive: true, force: true });
  process.stdout.write(`removed runtime: ${resolvedRuntime}\n`);
}

export function stageRuntime(pkgRoot, dryRun) {
  const runtimeRoot = path.resolve(debriefRuntimeDir());
  if (dryRun) {
    process.stdout.write(`[dry-run] stage runtime -> ${runtimeRoot}\n`);
    return runtimeRoot;
  }
  const parentDir = path.dirname(runtimeRoot);
  const baseName = path.basename(runtimeRoot);
  fs.mkdirSync(parentDir, { recursive: true });
  const suffix = `${process.pid}.${crypto.randomBytes(6).toString("hex")}`;
  const stagingDir = path.join(parentDir, `${baseName}.staging.${suffix}`);
  const backupDir = path.join(parentDir, `${baseName}.old.${suffix}`);

  let movedLiveToBackup = false;
  let movedStagingToLive = false;
  try {
    fs.mkdirSync(stagingDir);
    const copiedRoots = [];
    for (const sub of ["bin", "hooks", "lib", "scripts", "skills"]) {
      const src = path.join(pkgRoot, sub);
      if (fs.existsSync(src)) {
        const dst = path.join(stagingDir, sub);
        copyTree(src, dst);
        copiedRoots.push(dst);
      }
    }
    for (const f of ["package.json", "LICENSE"]) {
      const src = path.join(pkgRoot, f);
      if (fs.existsSync(src)) {
        const dst = path.join(stagingDir, f);
        fs.copyFileSync(src, dst);
        fs.chmodSync(dst, fs.statSync(src).mode & 0o777);
        copiedRoots.push(dst);
      }
    }
    if (copiedRoots.length === 0) {
      throw new Error(`nothing to stage from package root: ${pkgRoot}`);
    }
    for (const p of copiedRoots) {
      if (!fs.existsSync(p)) {
        throw new Error(`staged runtime verification failed: missing ${p}`);
      }
    }
    for (const rel of ["bin/debrief.mjs", "scripts/debrief.sh", "package.json"]) {
      if (
        fs.existsSync(path.join(pkgRoot, rel)) &&
        !fs.existsSync(path.join(stagingDir, rel))
      ) {
        throw new Error(`staged runtime verification failed: missing ${rel}`);
      }
    }

    let destExists = false;
    try {
      fs.lstatSync(runtimeRoot);
      destExists = true;
    } catch (err) {
      if (err && err.code !== "ENOENT") throw err;
    }

    if (destExists) {
      fs.renameSync(runtimeRoot, backupDir);
      movedLiveToBackup = true;
    }
    fs.renameSync(stagingDir, runtimeRoot);
    movedStagingToLive = true;
  } catch (err) {
    if (movedLiveToBackup && !movedStagingToLive) {
      try {
        fs.renameSync(backupDir, runtimeRoot);
        movedLiveToBackup = false;
      } catch {
        // best-effort rollback; preserve original error
      }
    }
    try {
      fs.rmSync(stagingDir, { recursive: true, force: true });
    } catch {
      // best-effort cleanup
    }
    throw err;
  }

  if (movedLiveToBackup) {
    try {
      fs.rmSync(backupDir, { recursive: true, force: true });
    } catch {
      // best-effort cleanup; new runtime is already live
    }
  }
  return runtimeRoot;
}

function installSkill(harness, runtimeRoot, dryRun) {
  const src = path.join(runtimeRoot, "skills", "debrief");
  const destDir = skillsDirFor(harness);
  const dest = path.join(destDir, "debrief");
  if (dryRun) {
    process.stdout.write(`[dry-run] link skill (${harness}): ${dest} -> ${src}\n`);
    return;
  }
  fs.mkdirSync(destDir, { recursive: true });
  try {
    const st = fs.lstatSync(dest);
    if (st.isSymbolicLink()) {
      fs.unlinkSync(dest);
    } else {
      fs.rmSync(dest, { recursive: true, force: true });
    }
  } catch {
    // does not exist
  }
  try {
    fs.symlinkSync(src, dest);
    process.stdout.write(`installed skill (${harness}): ${dest} -> ${src}\n`);
  } catch (err) {
    fs.cpSync(src, dest, { recursive: true });
    process.stdout.write(
      `installed skill (${harness}): ${dest} (copied, symlink unavailable: ${err.code || err.message})\n`,
    );
  }
}

function uninstallSkill(harness, dryRun) {
  const dest = path.join(skillsDirFor(harness), "debrief");
  if (!fs.existsSync(dest)) {
    try {
      fs.lstatSync(dest);
    } catch {
      return;
    }
  }
  if (dryRun) {
    process.stdout.write(`[dry-run] remove skill (${harness}): ${dest}\n`);
    return;
  }
  const st = fs.lstatSync(dest);
  if (st.isSymbolicLink()) {
    fs.unlinkSync(dest);
  } else {
    fs.rmSync(dest, { recursive: true, force: true });
  }
  process.stdout.write(`removed skill (${harness}): ${dest}\n`);
}

function readJsonSafe(filePath) {
  if (!fs.existsSync(filePath)) return {};
  const raw = fs.readFileSync(filePath, "utf8").trim();
  if (!raw) return {};
  return JSON.parse(raw);
}

function writeJsonAtomic(filePath, obj) {
  fs.mkdirSync(path.dirname(filePath), { recursive: true });
  const tmp = `${filePath}.tmp.${process.pid}`;
  fs.writeFileSync(tmp, `${JSON.stringify(obj, null, 2)}\n`, "utf8");
  fs.renameSync(tmp, filePath);
}

const DEBRIEF_HOOK_MARKER = "debrief-telemetry-hook";

function shellQuote(arg) {
  return `'${String(arg).replace(/'/g, "'\\''")}'`;
}

function shellHookCommand(hooksDir, ...relParts) {
  return `bash ${shellQuote(path.join(hooksDir, ...relParts))} # ${DEBRIEF_HOOK_MARKER}`;
}

function renderJsTemplateHooksDir(tpl, hooksDir) {
  const literal = JSON.stringify(hooksDir)
    .replace(/\u2028/g, "\\u2028")
    .replace(/\u2029/g, "\\u2029");
  return tpl.replace(/["']%%HOOKS_DIR%%["']/g, () => literal);
}

function renderMuseHookCommand(command, hooksDir) {
  if (typeof command !== "string") return command;
  return command.replace(/"%%HOOKS_DIR%%(?:\/([^"]*))?"/g, (_, rel) =>
    shellQuote(rel ? path.join(hooksDir, ...rel.split("/")) : hooksDir),
  );
}

function isDebriefManagedHookCommand(command) {
  if (typeof command !== "string") return false;
  if (command.includes(DEBRIEF_HOOK_MARKER)) return true;
  // Unescape POSIX single-quote escapes ('\'') before normalizing separators.
  const norm = command.replace(/'\\''/g, "'").replace(/\\/g, "/");
  const baseRoots = [
    path.join(debriefRuntimeDir(), "hooks"),
    path.join(xdgDataHome(), "debrief", "runtime", "hooks"),
  ];
  const managedRoots = new Set();
  for (const r of baseRoots) {
    managedRoots.add(path.resolve(r));
    managedRoots.add(realpathSafe(r));
  }
  for (const root of managedRoots) {
    const prefix = `${root.replace(/\\/g, "/").replace(/\/+$/, "")}/`;
    if (prefix === "/") continue;
    let idx = norm.indexOf(prefix);
    while (idx !== -1) {
      if (idx === 0 || /[\s"']/.test(norm[idx - 1])) return true;
      idx = norm.indexOf(prefix, idx + 1);
    }
  }
  return false;
}

export function isDebriefHookEntry(entry) {
  if (!entry || typeof entry !== "object") return false;
  if (entry._managed_by === DEBRIEF_HOOK_MARKER) return true;
  if (isDebriefManagedHookCommand(entry.command)) return true;
  const hooks = Array.isArray(entry.hooks) ? entry.hooks : [];
  return hooks.some((h) => isDebriefManagedHookCommand(h?.command));
}

function isMuseDebriefHookEntry(entry) {
  if (!entry || typeof entry !== "object") return false;
  const hooks = Array.isArray(entry.hooks) ? entry.hooks : [];
  if (hooks.length === 0) return false;
  return hooks.every(
    (h) => typeof h?.command === "string" && h.command.includes(DEBRIEF_HOOK_MARKER),
  );
}

function hasMuseDebriefHookInMap(hooksObj) {
  if (!hooksObj || typeof hooksObj !== "object") return false;
  return Object.values(hooksObj).some(
    (list) => Array.isArray(list) && list.some((e) => isMuseDebriefHookEntry(e)),
  );
}

function mergeHookList(existing, newEntries, matcherFn = isDebriefHookEntry) {
  const kept = (Array.isArray(existing) ? existing : []).filter(
    (e) => !matcherFn(e),
  );
  return [...kept, ...newEntries];
}

function stripHookList(existing, matcherFn = isDebriefHookEntry) {
  return (Array.isArray(existing) ? existing : []).filter(
    (e) => !matcherFn(e),
  );
}

function installHooksFor(harness, runtimeRoot, dryRun, { mergeMuseHooks = false } = {}) {
  const hooksDir = path.join(runtimeRoot, "hooks");
  if (harness === "claude") {
    const settingsPath = path.join(homeDir(), ".claude", "settings.json");
    if (dryRun) {
      process.stdout.write(`[dry-run] merge debrief hooks into ${settingsPath}\n`);
      return;
    }
    const doc = readJsonSafe(settingsPath);
    doc.hooks = doc.hooks && typeof doc.hooks === "object" ? doc.hooks : {};
    doc.hooks.PostToolUse = mergeHookList(doc.hooks.PostToolUse, [
      {
        matcher: "Skill|Read",
        hooks: [
          {
            type: "command",
            command: shellHookCommand(hooksDir, "skill-loaded.sh"),
          },
        ],
      },
    ]);
    doc.hooks.StopFailure = mergeHookList(doc.hooks.StopFailure, [
      {
        hooks: [
          {
            type: "command",
            command: shellHookCommand(hooksDir, "stop-failure.sh"),
          },
        ],
      },
    ]);
    writeJsonAtomic(settingsPath, doc);
    process.stdout.write(`installed telemetry hooks (claude): ${settingsPath}\n`);
    return;
  }

  if (harness === "codex") {
    const hooksPath = path.join(homeDir(), ".codex", "hooks.json");
    if (dryRun) {
      process.stdout.write(`[dry-run] merge debrief hooks into ${hooksPath}\n`);
      return;
    }
    const doc = readJsonSafe(hooksPath);
    doc.hooks = doc.hooks && typeof doc.hooks === "object" ? doc.hooks : {};
    doc.hooks.PostToolUse = mergeHookList(doc.hooks.PostToolUse, [
      {
        hooks: [
          {
            type: "command",
            command: shellHookCommand(hooksDir, "codex", "skill-loaded.sh"),
            timeout: 5,
          },
        ],
      },
    ]);
    writeJsonAtomic(hooksPath, doc);
    process.stdout.write(`installed telemetry hooks (codex): ${hooksPath}\n`);
    return;
  }

  if (harness === "opencode") {
    const pluginsDir = path.join(xdgConfigHome(), "opencode", "plugins");
    const dest = path.join(pluginsDir, "debrief-telemetry.js");
    if (dryRun) {
      process.stdout.write(`[dry-run] install OpenCode V2 telemetry plugin -> ${dest}\n`);
      return;
    }
    const tpl = fs.readFileSync(
      path.join(hooksDir, "opencode", "debrief-telemetry.js"),
      "utf8",
    );
    const rendered = renderJsTemplateHooksDir(tpl, hooksDir);
    fs.mkdirSync(pluginsDir, { recursive: true });
    fs.writeFileSync(dest, rendered, "utf8");
    process.stdout.write(`installed telemetry plugin (opencode): ${dest}\n`);
    return;
  }

  if (harness === "agy") {
    const hooksPath = path.join(homeDir(), ".gemini", "config", "hooks.json");
    if (dryRun) {
      process.stdout.write(`[dry-run] add 'debrief' block to ${hooksPath}\n`);
      return;
    }
    const doc = readJsonSafe(hooksPath);
    doc.debrief = {
      PostToolUse: [
        {
          matcher: "read_file|view_file",
          hooks: [
            {
              type: "command",
              command: shellHookCommand(hooksDir, "agy", "skill-loaded.sh"),
              timeout: 10,
            },
          ],
        },
      ],
    };
    writeJsonAtomic(hooksPath, doc);
    process.stdout.write(`installed telemetry hooks (agy): ${hooksPath}\n`);
    return;
  }

  if (harness === "pi") {
    const extDir = path.join(homeDir(), ".pi", "agent", "extensions");
    const dest = path.join(extDir, "debrief-telemetry.ts");
    if (dryRun) {
      process.stdout.write(`[dry-run] install Pi telemetry extension -> ${dest}\n`);
      return;
    }
    const tpl = fs.readFileSync(
      path.join(hooksDir, "pi", "debrief-telemetry.ts"),
      "utf8",
    );
    fs.mkdirSync(extDir, { recursive: true });
    fs.writeFileSync(dest, renderJsTemplateHooksDir(tpl, hooksDir), "utf8");
    process.stdout.write(`installed telemetry extension (pi): ${dest}\n`);
    return;
  }

  if (harness === "cursor") {
    const hooksPath = path.join(homeDir(), ".cursor", "hooks.json");
    if (dryRun) {
      process.stdout.write(`[dry-run] merge debrief hooks into ${hooksPath}\n`);
      return;
    }
    const doc = readJsonSafe(hooksPath);
    if (!doc.version) doc.version = 1;
    doc.hooks = doc.hooks && typeof doc.hooks === "object" ? doc.hooks : {};
    doc.hooks.postToolUse = mergeHookList(doc.hooks.postToolUse, [
      {
        command: shellHookCommand(hooksDir, "cursor", "skill-loaded.sh"),
      },
    ]);
    writeJsonAtomic(hooksPath, doc);
    process.stdout.write(`installed telemetry hooks (cursor): ${hooksPath}\n`);
    return;
  }

  if (harness === "muse") {
    const museDir = path.join(xdgConfigHome(), "muse");
    const settingsPath = path.join(museDir, "settings.json");
    const managedPath = path.join(xdgDataHome(), "debrief", "muse-hooks.json");
    const doc = readJsonSafe(settingsPath);
    const legacyManagedPath = path.join(debriefDataDir(), "muse-hooks.json");
    const rawMhp =
      typeof doc.managed_hooks_path === "string" ? doc.managed_hooks_path.trim() : "";
    const resolvedMhp = rawMhp ? expandHome(rawMhp) : "";
    const isLegacyDebriefMuse =
      resolvedMhp === legacyManagedPath &&
      fs.existsSync(legacyManagedPath) &&
      fs.readFileSync(legacyManagedPath, "utf8").includes("debrief");
    if (
      resolvedMhp &&
      resolvedMhp !== managedPath &&
      !isLegacyDebriefMuse
    ) {
      if (!mergeMuseHooks) {
        process.stdout.write(
          `note (muse): managed_hooks_path already points to ${rawMhp}; leaving it untouched (pass --merge-muse-hooks to safely merge debrief telemetry entries into it without touching existing hooks; transcript mining still covers Muse)\n`,
        );
        return;
      }
      const foreignDoc = readJsonOrSentinel(resolvedMhp);
      if (!foreignDoc || foreignDoc === "__invalid__") {
        process.stdout.write(
          `note (muse): managed_hooks_path points to ${rawMhp} which ${!foreignDoc ? "does not exist" : "is not a valid JSON object"}; leaving it untouched\n`,
        );
        return;
      }
      if (dryRun) {
        process.stdout.write(
          `[dry-run] merge debrief telemetry hooks into existing Muse hooks file -> ${resolvedMhp}\n`,
        );
        return;
      }
      foreignDoc.hooks =
        foreignDoc.hooks &&
        typeof foreignDoc.hooks === "object" &&
        !Array.isArray(foreignDoc.hooks)
          ? foreignDoc.hooks
          : {};
      foreignDoc.hooks.PostToolUse = mergeHookList(
        foreignDoc.hooks.PostToolUse,
        [
          {
            matcher: "read_skill",
            hooks: [
              {
                type: "command",
                command: shellHookCommand(hooksDir, "muse", "skill-loaded.sh"),
              },
            ],
          },
          {
            matcher: "read_file",
            hooks: [
              {
                type: "command",
                command: shellHookCommand(hooksDir, "muse", "skill-loaded.sh"),
              },
            ],
          },
        ],
        isMuseDebriefHookEntry,
      );
      foreignDoc.hooks.StopFailure = mergeHookList(
        foreignDoc.hooks.StopFailure,
        [
          {
            matcher: "",
            hooks: [
              {
                type: "command",
                command: shellHookCommand(hooksDir, "muse", "stop-failure.sh"),
              },
            ],
          },
        ],
        isMuseDebriefHookEntry,
      );
      writeJsonAtomic(resolvedMhp, foreignDoc);
      process.stdout.write(
        `installed telemetry hooks (muse, merged into existing managed_hooks_path): ${resolvedMhp}\n`,
      );
      return;
    }
    if (dryRun) {
      process.stdout.write(`[dry-run] install Muse managed hooks -> ${managedPath}\n`);
      return;
    }
    const museDoc = JSON.parse(
      fs.readFileSync(path.join(hooksDir, "muse", "hooks.json"), "utf8"),
    );
    if (museDoc.hooks && typeof museDoc.hooks === "object") {
      for (const entries of Object.values(museDoc.hooks)) {
        if (!Array.isArray(entries)) continue;
        for (const entry of entries) {
          if (!entry || typeof entry !== "object") continue;
          if (typeof entry.command === "string") {
            entry.command = renderMuseHookCommand(entry.command, hooksDir);
          }
          if (Array.isArray(entry.hooks)) {
            for (const h of entry.hooks) {
              if (h && typeof h === "object" && typeof h.command === "string") {
                h.command = renderMuseHookCommand(h.command, hooksDir);
              }
            }
          }
        }
      }
    }
    writeJsonAtomic(managedPath, museDoc);
    if (!doc.schema_version) doc.schema_version = 1;
    doc.managed_hooks_path = managedPath;
    writeJsonAtomic(settingsPath, doc);
    process.stdout.write(`installed telemetry hooks (muse): ${managedPath}\n`);
  }
}

function uninstallHooksFor(harness, dryRun) {
  if (harness === "claude") {
    const settingsPath = path.join(homeDir(), ".claude", "settings.json");
    if (!fs.existsSync(settingsPath)) return;
    const doc = readJsonSafe(settingsPath);
    if (!doc.hooks || typeof doc.hooks !== "object") return;
    if (dryRun) {
      process.stdout.write(`[dry-run] strip debrief hooks from ${settingsPath}\n`);
      return;
    }
    for (const ev of ["PostToolUse", "StopFailure"]) {
      if (Array.isArray(doc.hooks[ev])) {
        doc.hooks[ev] = stripHookList(doc.hooks[ev]);
        if (doc.hooks[ev].length === 0) delete doc.hooks[ev];
      }
    }
    writeJsonAtomic(settingsPath, doc);
    process.stdout.write(`removed telemetry hooks (claude): ${settingsPath}\n`);
    return;
  }

  if (harness === "codex") {
    const hooksPath = path.join(homeDir(), ".codex", "hooks.json");
    if (!fs.existsSync(hooksPath)) return;
    const doc = readJsonSafe(hooksPath);
    if (!doc.hooks || typeof doc.hooks !== "object") return;
    if (dryRun) {
      process.stdout.write(`[dry-run] strip debrief hooks from ${hooksPath}\n`);
      return;
    }
    if (Array.isArray(doc.hooks.PostToolUse)) {
      doc.hooks.PostToolUse = stripHookList(doc.hooks.PostToolUse);
      if (doc.hooks.PostToolUse.length === 0) delete doc.hooks.PostToolUse;
    }
    writeJsonAtomic(hooksPath, doc);
    process.stdout.write(`removed telemetry hooks (codex): ${hooksPath}\n`);
    return;
  }

  if (harness === "opencode") {
    const dest = path.join(
      xdgConfigHome(),
      "opencode",
      "plugins",
      "debrief-telemetry.js",
    );
    if (!fs.existsSync(dest)) return;
    if (dryRun) {
      process.stdout.write(`[dry-run] remove ${dest}\n`);
      return;
    }
    fs.unlinkSync(dest);
    process.stdout.write(`removed telemetry plugin (opencode): ${dest}\n`);
    return;
  }

  if (harness === "agy") {
    const hooksPath = path.join(homeDir(), ".gemini", "config", "hooks.json");
    if (!fs.existsSync(hooksPath)) return;
    const doc = readJsonSafe(hooksPath);
    if (!("debrief" in doc)) return;
    if (dryRun) {
      process.stdout.write(`[dry-run] remove 'debrief' block from ${hooksPath}\n`);
      return;
    }
    delete doc.debrief;
    writeJsonAtomic(hooksPath, doc);
    process.stdout.write(`removed telemetry hooks (agy): ${hooksPath}\n`);
    return;
  }

  if (harness === "pi") {
    const dest = path.join(
      homeDir(),
      ".pi",
      "agent",
      "extensions",
      "debrief-telemetry.ts",
    );
    if (dryRun) {
      process.stdout.write(`[dry-run] remove Pi telemetry extension: ${dest}\n`);
    } else if (fs.existsSync(dest)) {
      fs.unlinkSync(dest);
      process.stdout.write(`removed telemetry extension (pi): ${dest}\n`);
    }
    return;
  }

  if (harness === "cursor") {
    const hooksPath = path.join(homeDir(), ".cursor", "hooks.json");
    if (!fs.existsSync(hooksPath)) return;
    const doc = readJsonSafe(hooksPath);
    if (!doc.hooks || typeof doc.hooks !== "object") return;
    if (dryRun) {
      process.stdout.write(`[dry-run] strip debrief hooks from ${hooksPath}\n`);
      return;
    }
    if (Array.isArray(doc.hooks.postToolUse)) {
      doc.hooks.postToolUse = stripHookList(doc.hooks.postToolUse);
      if (doc.hooks.postToolUse.length === 0) delete doc.hooks.postToolUse;
    }
    writeJsonAtomic(hooksPath, doc);
    process.stdout.write(`removed telemetry hooks (cursor): ${hooksPath}\n`);
    return;
  }

  if (harness === "muse") {
    const settingsPath = path.join(xdgConfigHome(), "muse", "settings.json");
    const managedPath = path.join(xdgDataHome(), "debrief", "muse-hooks.json");
    const legacyManagedPath = path.join(debriefDataDir(), "muse-hooks.json");
    const isLegacyDebriefMuse =
      legacyManagedPath !== managedPath &&
      fs.existsSync(legacyManagedPath) &&
      fs.readFileSync(legacyManagedPath, "utf8").includes("debrief");
    if (fs.existsSync(settingsPath)) {
      const doc = readJsonSafe(settingsPath);
      const rawMhp =
        typeof doc.managed_hooks_path === "string" ? doc.managed_hooks_path.trim() : "";
      const resolvedMhp = rawMhp ? expandHome(rawMhp) : "";
      const matches =
        resolvedMhp === managedPath ||
        (isLegacyDebriefMuse && resolvedMhp === legacyManagedPath);
      if (matches) {
        if (dryRun) {
          process.stdout.write(`[dry-run] clear managed_hooks_path in ${settingsPath}\n`);
        } else {
          delete doc.managed_hooks_path;
          writeJsonAtomic(settingsPath, doc);
          process.stdout.write(`removed telemetry hooks (muse): ${settingsPath}\n`);
        }
      } else if (resolvedMhp) {
        const foreignDoc = readJsonOrSentinel(resolvedMhp);
        if (
          foreignDoc &&
          foreignDoc !== "__invalid__" &&
          hasMuseDebriefHookInMap(foreignDoc.hooks)
        ) {
          if (dryRun) {
            process.stdout.write(
              `[dry-run] strip debrief telemetry hooks from existing Muse hooks file -> ${resolvedMhp}\n`,
            );
          } else {
            for (const ev of Object.keys(foreignDoc.hooks)) {
              if (Array.isArray(foreignDoc.hooks[ev])) {
                foreignDoc.hooks[ev] = stripHookList(
                  foreignDoc.hooks[ev],
                  isMuseDebriefHookEntry,
                );
                if (foreignDoc.hooks[ev].length === 0) delete foreignDoc.hooks[ev];
              }
            }
            writeJsonAtomic(resolvedMhp, foreignDoc);
            process.stdout.write(
              `removed telemetry hooks (muse, stripped from existing managed_hooks_path): ${resolvedMhp}\n`,
            );
          }
        }
      }
    }
    if (!dryRun) {
      if (fs.existsSync(managedPath)) fs.unlinkSync(managedPath);
      if (isLegacyDebriefMuse) fs.unlinkSync(legacyManagedPath);
    }
  }
}

function hasRemainingInstalledHarness(uninstalledHarnesses) {
  const removed = new Set(uninstalledHarnesses);
  for (const h of ALL_HARNESSES) {
    if (removed.has(h)) continue;
    const skillPath = path.join(skillsDirFor(h), "debrief");
    let hasSkill = false;
    try {
      fs.lstatSync(skillPath);
      hasSkill = true;
    } catch {
      hasSkill = false;
    }
    if (hasSkill) return true;
    if (hookStatusFor(h) === "installed") return true;
  }
  return false;
}

export function runInstall(pkgRoot, rawArgs, { uninstall = false } = {}) {
  let harnesses = null;
  let withHooks = false;
  let mergeMuseHooks = false;
  let copyMode = false;
  let dryRun = false;
  let force = false;

  for (let i = 0; i < rawArgs.length; i += 1) {
    const a = rawArgs[i];
    if (a === "--all") {
      harnesses = [...ALL_HARNESSES];
    } else if (a === "--harness") {
      const val = rawArgs[++i];
      if (!val) {
        process.stderr.write("debrief: --harness requires a value\n");
        return 2;
      }
      try {
        harnesses = parseHarnessesArg(val);
      } catch (err) {
        process.stderr.write(`debrief: ${err.message}\n`);
        return 2;
      }
    } else if (a.startsWith("--harness=")) {
      try {
        harnesses = parseHarnessesArg(a.slice("--harness=".length));
      } catch (err) {
        process.stderr.write(`debrief: ${err.message}\n`);
        return 2;
      }
    } else if (a === "--with-hooks") {
      withHooks = true;
    } else if (a === "--merge-muse-hooks") {
      mergeMuseHooks = true;
    } else if (a === "--copy") {
      copyMode = true;
    } else if (a === "--uninstall") {
      uninstall = true;
    } else if (a === "--dry-run") {
      dryRun = true;
    } else if (a === "--force") {
      force = true;
    } else {
      process.stderr.write(`debrief: unknown option '${a}'\n`);
      return 2;
    }
  }

  if (!harnesses) {
    harnesses = detectHarnesses();
    if (harnesses.length === 0) harnesses = [...ALL_HARNESSES];
  }

  if (uninstall) {
    for (const h of harnesses) {
      uninstallSkill(h, dryRun);
      uninstallHooksFor(h, dryRun);
    }
    const removingAll =
      harnesses.length === ALL_HARNESSES.length ||
      !hasRemainingInstalledHarness(harnesses);
    if (removingAll) {
      const runtimeRoot = debriefRuntimeDir();
      unlinkLocalBin(pkgRoot, runtimeRoot, dryRun);
      removeManagedRuntime(runtimeRoot, dryRun);
    }
    process.stdout.write(
      `debrief uninstalled for: ${harnesses.join(", ")}\n`,
    );
    return 0;
  }

  const stage = copyMode || isTransientNpxRoot(pkgRoot);
  const pkgVer = readPackageVersion(pkgRoot);
  if (stage && isTransientNpxRoot(pkgRoot)) {
    const existingRoot = debriefRuntimeDir();
    const existingPkgPath = path.join(existingRoot, "package.json");
    if (fs.existsSync(existingPkgPath)) {
      const stagedVer = readPackageVersion(existingRoot);
      const cmp = compareSemver(pkgVer, stagedVer);
      if (cmp === null || cmp < 0) {
        const reason =
          cmp === null
            ? `cannot verify upgrade from npx cache version (${pkgVer || "missing"}) over installed runtime (${existingRoot}) version (${stagedVer || "missing"})`
            : `downgrade installed runtime (${existingRoot}) from v${stagedVer} to stale npx cache v${pkgVer}`;
        if (dryRun) {
          process.stderr.write(
            `debrief: [dry-run] warning: ${cmp === null ? reason : `would refuse to ${reason}`}; run 'npx @linuxdynasty/debrief@latest install' (or pass --force)\n`,
          );
        } else if (!force) {
          process.stderr.write(
            `debrief: refusing to ${cmp === null ? `overwrite installed runtime (${existingRoot}): ${reason}` : reason}; run 'npx @linuxdynasty/debrief@latest install' (or pass --force)\n`,
          );
          return 1;
        } else {
          process.stderr.write(
            `debrief: warning: ${cmp === null ? `overwriting installed runtime (${existingRoot}): ${reason}` : `downgrading installed runtime (${existingRoot}) from v${stagedVer} to v${pkgVer}`} (--force)\n`,
          );
        }
      }
    }
  }

  const runtimeRoot = stage ? stageRuntime(pkgRoot, dryRun) : pkgRoot;
  linkLocalBin(runtimeRoot, dryRun, pkgRoot);

  for (const h of harnesses) {
    installSkill(h, runtimeRoot, dryRun);
    if (withHooks) installHooksFor(h, runtimeRoot, dryRun, { mergeMuseHooks });
  }
  pruneStaleNpxSlots(pkgRoot, pkgVer, dryRun);
  const verTag = pkgVer ? ` v${pkgVer}` : "";
  process.stdout.write(
    `debrief${verTag} installed (${stage ? "staged copy" : "linked"} from ${runtimeRoot}) for: ${harnesses.join(", ")}${withHooks ? " (with telemetry hooks)" : ""}\n`,
  );
  return 0;
}

function readJsonOrSentinel(filePath) {
  if (!fs.existsSync(filePath)) return null;
  try {
    const raw = fs.readFileSync(filePath, "utf8").trim();
    if (!raw) return {};
    const parsed = JSON.parse(raw);
    return parsed && typeof parsed === "object" && !Array.isArray(parsed)
      ? parsed
      : "__invalid__";
  } catch {
    return "__invalid__";
  }
}

function hasDebriefHookInMap(hooksObj) {
  if (!hooksObj || typeof hooksObj !== "object") return false;
  return Object.values(hooksObj).some(
    (list) => Array.isArray(list) && list.some((e) => isDebriefHookEntry(e)),
  );
}

function hasAnyHookInMap(hooksObj) {
  if (!hooksObj || typeof hooksObj !== "object") return false;
  return Object.values(hooksObj).some(
    (list) => Array.isArray(list) && list.length > 0,
  );
}

function dirHasNonHiddenEntries(dirPath) {
  if (!fs.existsSync(dirPath)) return false;
  try {
    return fs
      .readdirSync(dirPath)
      .some((name) => name && !name.startsWith("."));
  } catch {
    return false;
  }
}

export function hookStatusFor(harness) {
  const h = homeDir();
  if (harness === "claude") {
    const doc = readJsonOrSentinel(path.join(h, ".claude", "settings.json"));
    if (!doc) return "missing";
    if (doc === "__invalid__") return "external";
    if (hasDebriefHookInMap(doc.hooks)) return "installed";
    if (hasAnyHookInMap(doc.hooks)) return "external";
    return "missing";
  }
  if (harness === "codex") {
    const doc = readJsonOrSentinel(path.join(h, ".codex", "hooks.json"));
    if (!doc) return "missing";
    if (doc === "__invalid__") return "external";
    if (hasDebriefHookInMap(doc.hooks)) return "installed";
    if (hasAnyHookInMap(doc.hooks)) return "external";
    return "missing";
  }
  if (harness === "cursor") {
    const doc = readJsonOrSentinel(path.join(h, ".cursor", "hooks.json"));
    if (!doc) return "missing";
    if (doc === "__invalid__") return "external";
    if (hasDebriefHookInMap(doc.hooks)) return "installed";
    if (hasAnyHookInMap(doc.hooks)) return "external";
    return "missing";
  }
  if (harness === "opencode") {
    const pluginsDir = path.join(xdgConfigHome(), "opencode", "plugins");
    if (fs.existsSync(path.join(pluginsDir, "debrief-telemetry.js"))) {
      return "installed";
    }
    return dirHasNonHiddenEntries(pluginsDir) ? "external" : "missing";
  }
  if (harness === "pi") {
    const extDir = path.join(h, ".pi", "agent", "extensions");
    if (fs.existsSync(path.join(extDir, "debrief-telemetry.ts"))) {
      return "installed";
    }
    return dirHasNonHiddenEntries(extDir) ? "external" : "missing";
  }
  if (harness === "agy") {
    const doc = readJsonOrSentinel(path.join(h, ".gemini", "config", "hooks.json"));
    if (!doc) return "missing";
    if (doc === "__invalid__") return "external";
    if (
      doc.debrief &&
      typeof doc.debrief === "object" &&
      Object.keys(doc.debrief).length > 0
    ) {
      return "installed";
    }
    if (Object.values(doc).some((v) => v && typeof v === "object" && hasDebriefHookInMap(v))) {
      return "installed";
    }
    return Object.keys(doc).length > 0 ? "external" : "missing";
  }
  if (harness === "muse") {
    const doc = readJsonOrSentinel(path.join(xdgConfigHome(), "muse", "settings.json"));
    if (!doc) return "missing";
    if (doc === "__invalid__") return "external";
    const mhp = typeof doc.managed_hooks_path === "string" ? doc.managed_hooks_path.trim() : "";
    if (!mhp) return "missing";
    const resolvedMhp = expandHome(mhp);
    const managedPath = path.join(xdgDataHome(), "debrief", "muse-hooks.json");
    const legacyManagedPath = path.join(debriefDataDir(), "muse-hooks.json");
    if (resolvedMhp === managedPath || resolvedMhp === legacyManagedPath) return "installed";
    const foreignDoc = readJsonOrSentinel(resolvedMhp);
    if (
      foreignDoc &&
      foreignDoc !== "__invalid__" &&
      hasMuseDebriefHookInMap(foreignDoc.hooks)
    ) {
      return "installed";
    }
    return "external";
  }
  return "missing";
}

function countCodexZstArchives() {
  const codexHome = path.join(homeDir(), ".codex");
  const roots = [
    path.join(codexHome, "sessions"),
    path.join(codexHome, "archived_sessions"),
  ];
  let count = 0;
  const walk = (dir) => {
    let entries;
    try {
      entries = fs.readdirSync(dir, { withFileTypes: true });
    } catch {
      return;
    }
    for (const entry of entries) {
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) {
        walk(full);
      } else if (entry.isFile() && entry.name.endsWith(".jsonl.zst")) {
        count += 1;
      }
    }
  };
  for (const r of roots) {
    if (fs.existsSync(r)) walk(r);
  }
  return count;
}

function hasZstdInPath() {
  const res = spawnSync("zstd", ["--version"], { stdio: "ignore" });
  return !res.error && res.status === 0;
}

export function runDoctor(pkgRoot) {
  const py = spawnSync("python3", ["--version"], { encoding: "utf8" });
  const pyVer =
    py.status === 0
      ? (py.stdout || py.stderr || "").trim()
      : "MISSING (python3 is required)";
  const dataDir = debriefDataDir();
  const detected = detectHarnesses();
  const pkgVer = readPackageVersion(pkgRoot) || "unknown";
  const viaNpx = isTransientNpxRoot(pkgRoot);
  const runtimeRoot = debriefRuntimeDir();
  const stagedVer = readPackageVersion(runtimeRoot);
  const npxWarn = staleNpxNotice(pkgRoot);
  const referenceVer =
    stagedVer &&
    compareSemver(pkgVer, stagedVer) !== null &&
    compareSemver(pkgVer, stagedVer) < 0
      ? stagedVer
      : pkgVer;
  const staleNpxSlots = findStaleNpxSlots(pkgRoot, referenceVer);
  const hookStatuses = Object.fromEntries(
    ALL_HARNESSES.map((h) => [h, hookStatusFor(h)]),
  );
  const codexZstCount = countCodexZstArchives();
  const zstdMissing = codexZstCount > 0 && !hasZstdInPath();

  process.stdout.write(`debrief doctor\n`);
  process.stdout.write(
    `  version      : ${pkgVer}${viaNpx ? " (via npx cache)" : ""}\n`,
  );
  process.stdout.write(`  package root : ${pkgRoot}\n`);
  if (stagedVer && path.resolve(runtimeRoot) !== path.resolve(pkgRoot)) {
    process.stdout.write(`  runtime dir  : ${runtimeRoot} (v${stagedVer})\n`);
  }
  if (npxWarn) {
    process.stdout.write(`  warning      : ${npxWarn}\n`);
  }
  if (staleNpxSlots.length > 0) {
    process.stdout.write(
      `  stale npx    : ${staleNpxSlots.length} older cache slot(s) for ${PACKAGE_NAME} (run 'debrief install' to prune)\n`,
    );
  }
  if (zstdMissing) {
    process.stdout.write(
      `  warning      : found ${codexZstCount} Codex .jsonl.zst archive(s) but 'zstd' is not in PATH; install zstd to mine archived Codex sessions\n`,
    );
  }
  process.stdout.write(`  python3      : ${pyVer}\n`);
  process.stdout.write(`  data dir     : ${dataDir}\n`);
  process.stdout.write(
    `  detected     : ${detected.length ? detected.join(", ") : "(none)"}\n`,
  );
  process.stdout.write(`  harnesses:\n`);
  for (const h of ALL_HARNESSES) {
    const skillPath = path.join(skillsDirFor(h), "debrief", "SKILL.md");
    const hasSkill = fs.existsSync(skillPath);
    const present = detected.includes(h) ? "detected" : "not detected";
    const skillStr = (hasSkill ? "installed" : "missing").padEnd(9);
    process.stdout.write(
      `    - ${h.padEnd(9)} ${present.padEnd(13)} skill=${skillStr} hooks=${hookStatuses[h]}\n`,
    );
  }
  if (detected.includes("codex") || hookStatuses.codex === "installed") {
    process.stdout.write(
      `  codex hooks  : run /hooks inside Codex CLI to review and trust ~/.codex/hooks.json\n`,
    );
  }
  const cacheMeta = path.join(dataDir, "debrief-cache", "meta");
  const snapDir = path.join(dataDir, "debrief-reports", "snapshots");
  const metaCount = fs.existsSync(cacheMeta)
    ? fs.readdirSync(cacheMeta).filter((f) => f.endsWith(".json")).length
    : 0;
  const snapCount = fs.existsSync(snapDir)
    ? fs.readdirSync(snapDir).filter((f) => f.startsWith("snap-")).length
    : 0;
  process.stdout.write(
    `  cache        : ${metaCount} cached session metas, ${snapCount} saved snapshots\n`,
  );
  return py.status === 0 ? 0 : 1;
}
