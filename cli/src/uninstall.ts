import { execFileSync } from "node:child_process";
import { existsSync, lstatSync, readFileSync, readlinkSync, rmSync, writeFileSync } from "node:fs";
import { homedir, platform } from "node:os";
import { join, resolve } from "node:path";

/// What `kanban uninstall` does to one thing it found.
export type UninstallStep =
  /// Delete a file, directory or link.
  | { kind: "remove"; path: string; what: string; separateConfirm?: boolean }
  /// Rewrite a JSON file without Kanban's entries.
  | { kind: "edit"; path: string; what: string; apply: (root: any) => any }
  /// Run a command; a failure is reported, not fatal.
  | { kind: "run"; argv: string[]; what: string; separateConfirm?: boolean }
  /// Shown, never touched.
  | { kind: "keep"; path: string; what: string };

export interface UninstallPlanOptions {
  /// The home directory to clean. Default the user's.
  home?: string;
  /// The Kanban home. Default KANBAN_CODE_HOME, else <home>/.kanban-code.
  kanbanHome?: string;
  /// Also delete the vault's Keychain key.
  keychain?: boolean;
  /// The app bundles to offer for removal. Default /Applications/KanbanCode.app,
  /// this checkout's build/KanbanCode.app and the bundle this CLI runs from.
  appBundles?: string[];
  /// Whether tmux is there to ask. Default: found on PATH.
  hasTmux?: boolean;
  platform?: NodeJS.Platform;
}

const KANBAN_MARKER = ".kanban-code/";

function readJson(path: string): any {
  try {
    return JSON.parse(readFileSync(path, "utf-8"));
  } catch {
    return undefined;
  }
}

function isLink(path: string): boolean {
  try {
    return lstatSync(path).isSymbolicLink();
  } catch {
    return false;
  }
}

function exists(path: string): boolean {
  return existsSync(path) || isLink(path);
}

/// A hooks table (`{Event: [{matcher, hooks: [{command}]}]}`) without the
/// entries that call a script in a Kanban home. Groups and events left empty
/// go too. Returns the number of entries removed.
export function stripKanbanHooks(hooks: Record<string, any> | undefined): number {
  if (!hooks || typeof hooks !== "object") return 0;
  let removed = 0;
  for (const event of Object.keys(hooks)) {
    const groups = Array.isArray(hooks[event]) ? hooks[event] : [];
    const kept: any[] = [];
    for (const group of groups) {
      const entries = Array.isArray(group?.hooks) ? group.hooks : [];
      const left = entries.filter((h: any) => !String(h?.command ?? "").includes(KANBAN_MARKER));
      removed += entries.length - left.length;
      if (left.length > 0) kept.push({ ...group, hooks: left });
      else if (entries.length === 0) kept.push(group);
    }
    if (kept.length > 0) hooks[event] = kept;
    else delete hooks[event];
  }
  return removed;
}

function hasKanbanHooks(path: string): boolean {
  const root = readJson(path);
  if (!root?.hooks) return false;
  return stripKanbanHooks(structuredClone(root.hooks)) > 0;
}

function onPath(bin: string): boolean {
  try {
    execFileSync("/bin/sh", ["-c", `command -v ${bin}`], { stdio: "ignore" });
    return true;
  } catch {
    return false;
  }
}

/// The tmux sessions the cards in links.json run in.
function cardSessions(kanbanHome: string): string[] {
  const raw = readJson(join(kanbanHome, "links.json"));
  const links: any[] = Array.isArray(raw) ? raw : Array.isArray(raw?.links) ? raw.links : [];
  const names = new Set<string>();
  for (const link of links) {
    const tmux = link?.tmuxLink;
    if (typeof tmux?.sessionName === "string" && !tmux.sessionName.startsWith("rush-")) names.add(tmux.sessionName);
    for (const extra of tmux?.extraSessions ?? []) if (typeof extra === "string") names.add(extra);
  }
  return [...names];
}

/// The worktrees the cards point at, which hold the user's work.
function cardWorktrees(kanbanHome: string): string[] {
  const raw = readJson(join(kanbanHome, "links.json"));
  const links: any[] = Array.isArray(raw) ? raw : Array.isArray(raw?.links) ? raw.links : [];
  const paths = new Set<string>();
  for (const link of links) {
    const path = link?.worktreeLink?.path;
    if (typeof path === "string" && existsSync(path)) paths.add(path);
  }
  return [...paths];
}

/// The app bundles that may hold Kanban Code: the installed app, this
/// checkout's build, and the bundle this CLI ships inside.
function defaultAppBundles(): string[] {
  const here = import.meta.dirname;
  const bundles = ["/Applications/KanbanCode.app", resolve(here, "..", "..", "build", "KanbanCode.app")];
  const inside = here.indexOf(".app/Contents/");
  if (inside >= 0) bundles.push(here.slice(0, inside + 4));
  return [...new Set(bundles)];
}

/// Everything `kanban uninstall` would do, in the order it does it. Reads
/// only: nothing is changed until runUninstall.
export function planUninstall(opts: UninstallPlanOptions = {}): UninstallStep[] {
  const home = opts.home ?? homedir();
  const kanbanHome = opts.kanbanHome ?? (opts.home ? join(home, ".kanban-code") : process.env.KANBAN_CODE_HOME || join(home, ".kanban-code"));
  const claudeDir = opts.home ? join(home, ".claude") : process.env.CLAUDE_CONFIG_DIR || join(home, ".claude");
  const codexDir = opts.home ? join(home, ".codex") : process.env.CODEX_HOME || join(home, ".codex");
  const os = opts.platform ?? platform();
  const steps: UninstallStep[] = [];

  // Sessions first: they run out of the Kanban home.
  if (opts.hasTmux ?? onPath("tmux")) {
    for (const name of cardSessions(kanbanHome)) {
      steps.push({ kind: "run", argv: ["tmux", "kill-session", "-t", name], what: `tmux session ${name}` });
    }
  }

  // Hooks Kanban put into other tools' global settings when asked to.
  const codexHooks = join(codexDir, "hooks.json");
  if (hasKanbanHooks(codexHooks)) {
    steps.push({ kind: "edit", path: codexHooks, what: "Kanban hooks in Codex's hooks.json", apply: (root) => (stripKanbanHooks(root.hooks), root) });
  }
  const geminiSettings = join(home, ".gemini", "settings.json");
  if (hasKanbanHooks(geminiSettings)) {
    steps.push({ kind: "edit", path: geminiSettings, what: "Kanban hooks in Gemini's settings.json", apply: (root) => (stripKanbanHooks(root.hooks), root) });
  }
  const claudeSettings = join(claudeDir, "settings.json");
  const optIns = readJson(join(kanbanHome, "global-opt-ins.json")) ?? {};
  const claudeRoot = readJson(claudeSettings);
  if (optIns.cleanupPeriodDays === true && claudeRoot?.cleanupPeriodDays === 99999) {
    steps.push({
      kind: "edit",
      path: claudeSettings,
      what: "cleanupPeriodDays Kanban set in Claude's settings.json",
      apply: (root) => {
        delete root.cleanupPeriodDays;
        return root;
      },
    });
  }
  if (claudeRoot?.hooks && stripKanbanHooks(structuredClone(claudeRoot.hooks)) > 0) {
    steps.push({ kind: "edit", path: claudeSettings, what: "Kanban hooks in Claude's settings.json", apply: (root) => (stripKanbanHooks(root.hooks), root) });
  }

  // The kanban-code skill, when an older build linked it into ~/.claude.
  const skillLink = join(claudeDir, "skills", "kanban-code");
  if (isLink(skillLink) && readlinkSync(skillLink).replace(/\/+$/, "").endsWith(join(".claude", "skills", "kanban-code"))) {
    steps.push({ kind: "remove", path: skillLink, what: "kanban-code skill link" });
  }

  // The CLI wrappers `make install-cli` writes.
  for (const [name, target] of [["kanban", "cli/dist/kanban.js"], ["kv", "cli/dist/kv.js"]]) {
    const path = join(home, ".local", "bin", name);
    let content = "";
    try {
      content = readFileSync(path, "utf-8");
    } catch {
      continue;
    }
    if (content.includes(target)) steps.push({ kind: "remove", path, what: `${name} command` });
  }

  // Rush plugins from `make rush-plugins`.
  const rushHomes = [process.env.RUSH_HOME && !opts.home ? process.env.RUSH_HOME : undefined, join(home, ".config", "rush"), join(home, ".config", "agtop")];
  for (const rushHome of rushHomes) {
    if (!rushHome) continue;
    const plugin = join(rushHome, "plugins", "kanban-vault");
    if (exists(plugin)) steps.push({ kind: "remove", path: plugin, what: "kanban-vault rush plugin" });
  }

  if (exists(kanbanHome)) {
    steps.push({ kind: "remove", path: kanbanHome, what: "Kanban data: boards, logs, scripts, settings, images, channels, vault files" });
  }

  if (os === "darwin") {
    steps.push({ kind: "run", argv: ["defaults", "delete", "com.kanban-code.app"], what: "app preferences" });
    if (opts.keychain) {
      steps.push({
        kind: "run",
        argv: ["security", "delete-generic-password", "-s", "io.kanbancode.vault", "-a", "age-identity"],
        what: "vault Keychain key (vault secrets become unreadable for good)",
        separateConfirm: true,
      });
    }
  }

  for (const bundle of opts.appBundles ?? defaultAppBundles()) {
    if (exists(bundle)) steps.push({ kind: "remove", path: bundle, what: "Kanban Code app", separateConfirm: true });
  }

  for (const worktree of cardWorktrees(kanbanHome)) {
    steps.push({ kind: "keep", path: worktree, what: "card worktree (your work)" });
  }
  const projects = join(claudeDir, "projects");
  if (exists(projects)) steps.push({ kind: "keep", path: projects, what: "Claude's own session transcripts" });

  return steps;
}

export interface UninstallReport {
  done: string[];
  failed: string[];
  skipped: string[];
  kept: string[];
}

export interface RunUninstallOptions {
  dryRun?: boolean;
  /// Asked once per step marked separateConfirm. Default: yes.
  confirm?: (question: string) => boolean;
  /// Runs a command. Default execFileSync.
  run?: (argv: string[]) => void;
}

function describe(step: UninstallStep): string {
  switch (step.kind) {
    case "run":
      return `${step.what} (${step.argv.join(" ")})`;
    default:
      return `${step.what}: ${step.path}`;
  }
}

/// Carry out a plan. Every step is attempted; what failed is reported.
export function runUninstall(steps: UninstallStep[], opts: RunUninstallOptions = {}): UninstallReport {
  const report: UninstallReport = { done: [], failed: [], skipped: [], kept: [] };
  const confirm = opts.confirm ?? (() => true);
  const run = opts.run ?? ((argv: string[]) => void execFileSync(argv[0], argv.slice(1), { stdio: "ignore" }));
  for (const step of steps) {
    const label = describe(step);
    if (step.kind === "keep") {
      report.kept.push(label);
      continue;
    }
    if ((step.kind === "remove" || step.kind === "run") && step.separateConfirm && !opts.dryRun && !confirm(`Also remove ${label}?`)) {
      report.skipped.push(label);
      continue;
    }
    if (opts.dryRun) {
      report.done.push(label);
      continue;
    }
    try {
      if (step.kind === "remove") {
        rmSync(step.path, { recursive: true, force: true });
      } else if (step.kind === "edit") {
        const root = readJson(step.path);
        if (root) writeFileSync(step.path, JSON.stringify(step.apply(root), null, 2) + "\n");
      } else {
        run(step.argv);
      }
      report.done.push(label);
    } catch (e: any) {
      report.failed.push(`${label}: ${String(e?.message ?? e).split("\n")[0]}`);
    }
  }
  return report;
}

/// The text `kanban uninstall` shows before asking.
export function formatPlan(steps: UninstallStep[]): string {
  const act = steps.filter((s) => s.kind !== "keep");
  const keep = steps.filter((s) => s.kind === "keep");
  const lines: string[] = [];
  if (act.length === 0) lines.push("Nothing of Kanban Code to remove.");
  else {
    lines.push("Kanban Code uninstall will:");
    for (const s of act) lines.push(`  - ${s.kind === "edit" ? "edit" : "remove"} ${describe(s)}${(s.kind === "remove" || s.kind === "run") && s.separateConfirm ? " [asks first]" : ""}`);
  }
  if (keep.length > 0) {
    lines.push("", "Left in place (delete yourself if you want):");
    for (const s of keep) lines.push(`  - ${describe(s)}`);
  }
  lines.push("", "On a remote machine that ran cards, run there: ssh <machine> 'kanban uninstall --yes'");
  return lines.join("\n");
}

