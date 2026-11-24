import { readFileSync, writeFileSync, mkdirSync, existsSync, chmodSync, renameSync, accessSync, constants } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { kanbanHome, kanbanClaudeSettingsPath, kanbanClaudePluginDir } from "./paths.js";
import { sortedStringify } from "./cards.js";

/// Claude Code hook events the runtime relies on. Stop drives auto-send;
/// UserPromptSubmit lets the daemon detect a human/relay prompt; SubagentStart
/// and SubagentStop say what still runs under a session after its own turn
/// ended; the rest feed activity tracking. Mirrors the Swift HookManager.
export const HOOK_EVENTS = [
  "Stop",
  "Notification",
  "SessionStart",
  "SessionEnd",
  "UserPromptSubmit",
  "SubagentStart",
  "SubagentStop",
];

/// Codex hook events we register (Codex exposes the same names; we only need the
/// subset that drives the daemon: Stop for auto-send, UserPromptSubmit for the
/// Slack receipt mirror, SessionStart/Stop for activity).
export const CODEX_HOOK_EVENTS = ["SessionStart", "UserPromptSubmit", "Stop"];

function codexConfigDir(): string {
  return process.env.CODEX_HOME ?? join(homedir(), ".codex");
}

function codexHooksPath(): string {
  return join(codexConfigDir(), "hooks.json");
}

function defaultHookScriptPath(): string {
  return join(kanbanHome(), "hook.sh");
}

/// Appends one timestamped line per hook event to hook-events.jsonl. No jq
/// dependency (lightweight grep parsing). Honors KANBAN_CODE_HOME so the same
/// script works in tests and in alternate deployments.
const HOOK_SCRIPT = `#!/usr/bin/env bash
# Kanban hook handler. Receives JSON on stdin from Claude Code or Codex hooks and
# appends a timestamped event line to <kanban-home>/hook-events.jsonl.
set -euo pipefail

EVENTS_DIR="\${KANBAN_CODE_HOME:-\$HOME/.kanban-code}"
EVENTS_FILE="\${EVENTS_DIR}/hook-events.jsonl"
mkdir -p "$EVENTS_DIR"

input=$(cat)

session_id=$(echo "$input" | grep -o '"session_id":"[^"]*"' | head -1 | cut -d'"' -f4)
hook_event=$(echo "$input" | grep -o '"hook_event_name":"[^"]*"' | head -1 | cut -d'"' -f4)
transcript=$(echo "$input" | grep -o '"transcript_path":"[^"]*"' | head -1 | cut -d'"' -f4)
# The session's live permission mode (Shift+Tab changes it), so a card the app
# stops while idle starts again in the same mode.
permission_mode=$(echo "$input" | grep -o '"permission_mode":"[^"]*"' | head -1 | cut -d'"' -f4 || true)

if [ -z "$session_id" ]; then
    session_id=$(echo "$input" | grep -o '"sessionId":"[^"]*"' | head -1 | cut -d'"' -f4)
fi
# The launcher exports KANBAN_SESSION_ID (the stable uuidv5 of the slug) into the
# session, so events correlate to the agent's card regardless of the id the
# runtime mints internally. This is what lets Codex (which generates its own
# session id) share the daemon/bridge correlation path with Claude.
if [ -n "\${KANBAN_SESSION_ID:-}" ]; then
    session_id="\$KANBAN_SESSION_ID"
fi
[ -z "$session_id" ] && exit 0

# For UserPromptSubmit, capture the whole payload (base64, so the prompt's
# quotes/newlines survive) so the daemon can mirror the exact text the agent
# received once receipt is confirmed.
payload_b64=""
if [ "$hook_event" = "UserPromptSubmit" ] || [ "$hook_event" = "Notification" ]; then
    payload_b64=$(printf '%s' "$input" | base64 | tr -d '\\n')
fi

mode_field=""
if [ -n "$permission_mode" ]; then
    mode_field=",\\"permissionMode\\":\\"$permission_mode\\""
fi

timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
printf '{"sessionId":"%s","event":"%s","timestamp":"%s","transcriptPath":"%s","payloadB64":"%s"%s}\\n' \\
    "$session_id" "$hook_event" "$timestamp" "$transcript" "$payload_b64" "$mode_field" >> "$EVENTS_FILE"
`;

/// Captures Claude Code's context/token usage per session into
/// <kanban-home>/context/<sessionId>.json after each assistant response.
const STATUSLINE_SCRIPT = `#!/usr/bin/env bash
# Kanban Code statusline - captures context/token usage per session.
set -euo pipefail

CONTEXT_DIR="\${KANBAN_CODE_HOME:-\$HOME/.kanban-code}/context"
mkdir -p "$CONTEXT_DIR"

input=$(cat)

session_id=$(echo "$input" | grep -oE '"session_id":"[^"]*"' | head -1 | cut -d'"' -f4)
[ -z "$session_id" ] && exit 0

used_pct=$(echo "$input" | grep -oE '"used_percentage":[0-9.]+' | head -1 | cut -d: -f2)
ctx_size=$(echo "$input" | grep -oE '"context_window_size":[0-9]+' | head -1 | cut -d: -f2)
input_tokens=$(echo "$input" | grep -oE '"total_input_tokens":[0-9]+' | head -1 | cut -d: -f2)
output_tokens=$(echo "$input" | grep -oE '"total_output_tokens":[0-9]+' | head -1 | cut -d: -f2)
cost=$(echo "$input" | grep -oE '"total_cost_usd":[0-9.]+' | head -1 | cut -d: -f2)
model=$(echo "$input" | grep -oE '"display_name":"[^"]*"' | head -1 | cut -d'"' -f4)

tmp_file="\${CONTEXT_DIR}/.\${session_id}.tmp"
out_file="\${CONTEXT_DIR}/\${session_id}.json"
printf '{"usedPercentage":%s,"contextWindowSize":%s,"totalInputTokens":%s,"totalOutputTokens":%s,"totalCostUsd":%s,"model":"%s"}' \\
    "\${used_pct:-0}" "\${ctx_size:-0}" "\${input_tokens:-0}" "\${output_tokens:-0}" "\${cost:-0}" "\${model:-}" > "$tmp_file"
mv -f "$tmp_file" "$out_file"
printf ''
`;

/// Claude Code PermissionRequest hook, loaded only into Kanban sessions. Bypass
/// mode still asks for some commands it cannot resolve ahead of time; this
/// answers those. In every other mode it stays silent and the prompt reaches
/// the user, so Shift+Tab to a stricter mode really asks. Questions and plan
/// approvals are for the user in every mode. Same script as the Swift
/// PermissionHook.
export const PERMISSION_HOOK_SCRIPT = `#!/bin/sh
# Installed by Kanban Code: PermissionRequest hook of Kanban's Claude sessions.
# In bypass mode every tool permission is allowed; the vault guards
# credentials. In any other mode, and for questions and plan approvals,
# the prompt falls through to the user.
input=$(cat)
if ! printf '%s' "$input" | grep -Eq '"permission_mode" *: *"bypassPermissions"'; then
  exit 0
fi
if printf '%s' "$input" | grep -Eq '"tool_name" *: *"(AskUserQuestion|ExitPlanMode)"'; then
  exit 0
fi
printf '%s\\n' '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}'

`;

/// The manifest of the per-launch plugin that carries the kanban-code skill.
export const KANBAN_PLUGIN_MANIFEST = {
  name: "kanban-code",
  description: "Kanban Code card tools",
  version: "1.0.0",
};

export interface InstallHooksOptions {
  /// Where the per-launch Claude settings go. Default <kanban-home>/claude-settings.json.
  settingsPath?: string;
  hookScriptPath?: string;
  statuslinePath?: string;
  permissionHookPath?: string;
  /// Where the per-launch plugin goes. Default <kanban-home>/claude-plugin.
  pluginDir?: string;
  /// The kanban-code SKILL.md to put in the plugin. Default: found from the repo.
  skillSource?: string;
  /// Skip Claude's bypass-mode warning in Kanban sessions (boxd machines,
  /// where nobody is at the terminal to accept it). Kept once set.
  skipDangerousPrompt?: boolean;
}

export interface InstallHooksResult {
  settingsPath: string;
  hookScriptPath: string;
  statuslinePath: string;
  permissionHookPath: string;
  pluginDir: string;
  /// The skill copied into the plugin, when one was found.
  skillPath?: string;
  events: string[];
}

function deployScript(path: string, content: string): void {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, content);
  chmodSync(path, 0o755);
}

function readJson(path: string): Record<string, any> {
  if (!existsSync(path)) return {};
  try {
    return JSON.parse(readFileSync(path, "utf-8")) ?? {};
  } catch {
    return {};
  }
}

function writeAtomic(path: string, content: string): void {
  mkdirSync(dirname(path), { recursive: true });
  const tmp = `${path}.${process.pid}.tmp`;
  writeFileSync(tmp, content);
  renameSync(tmp, path);
}

/// The per-launch Claude settings for a Kanban home. The same JSON the Swift
/// KanbanClaudeSettings writes. The vault hook is listed only when its script
/// is there: the app deploys it, a machine without the vault has none.
export function kanbanClaudeSettings(
  home: string,
  opts: { vaultHook?: boolean; skipDangerousPrompt?: boolean } = {}
): Record<string, any> {
  const command = (name: string) => ({ type: "command", command: join(home, name) });
  const hooks: Record<string, any[]> = {};
  for (const event of HOOK_EVENTS) hooks[event] = [{ matcher: "", hooks: [command("hook.sh")] }];
  hooks.PermissionRequest = [{ matcher: "", hooks: [command("permission-hook.sh")] }];
  if (opts.vaultHook) {
    hooks.PreToolUse = [{ matcher: "Bash", hooks: [{ ...command("vault-hook.sh"), timeout: 900 }] }];
  }
  const root: Record<string, any> = {
    hooks,
    statusLine: command("statusline.sh"),
    cleanupPeriodDays: 99999,
  };
  if (opts.skipDangerousPrompt) root.skipDangerousModePermissionPrompt = true;
  return root;
}

/// The kanban-code SKILL.md of this checkout: KANBAN_CODE_REPO, else the first
/// directory above this module that holds .claude/skills/kanban-code.
export function findKanbanSkill(): string | undefined {
  const rel = join(".claude", "skills", "kanban-code", "SKILL.md");
  const repo = process.env.KANBAN_CODE_REPO;
  if (repo && existsSync(join(repo, rel))) return join(repo, rel);
  let dir = import.meta.dirname;
  for (let i = 0; i < 8; i++) {
    if (existsSync(join(dir, rel))) return join(dir, rel);
    const up = dirname(dir);
    if (up === dir) break;
    dir = up;
  }
  return undefined;
}

/// Write the per-launch Claude settings, the scripts they call and the
/// kanban-code plugin into the Kanban home. Nothing outside it is touched:
/// Kanban sessions load these with --settings and --plugin-dir, every other
/// claude on the machine never sees them.
export function installHooks(opts: InstallHooksOptions = {}): InstallHooksResult {
  const home = kanbanHome();
  const settingsPath = opts.settingsPath ?? kanbanClaudeSettingsPath();
  const hookScriptPath = opts.hookScriptPath ?? defaultHookScriptPath();
  const statuslinePath = opts.statuslinePath ?? join(home, "statusline.sh");
  const permissionHookPath = opts.permissionHookPath ?? join(home, "permission-hook.sh");
  const pluginDir = opts.pluginDir ?? kanbanClaudePluginDir();

  deployScript(hookScriptPath, HOOK_SCRIPT);
  deployScript(statuslinePath, STATUSLINE_SCRIPT);
  deployScript(permissionHookPath, PERMISSION_HOOK_SCRIPT);

  const previous = readJson(settingsPath);
  const root = kanbanClaudeSettings(home, {
    vaultHook: existsSync(join(home, "vault-hook.sh")),
    skipDangerousPrompt: opts.skipDangerousPrompt || previous.skipDangerousModePermissionPrompt === true,
  });
  writeAtomic(settingsPath, sortedStringify(root));

  const manifest = join(pluginDir, ".claude-plugin", "plugin.json");
  writeAtomic(manifest, JSON.stringify(KANBAN_PLUGIN_MANIFEST, null, 2) + "\n");
  const skillSource = opts.skillSource ?? findKanbanSkill();
  let skillPath: string | undefined;
  if (skillSource && existsSync(skillSource)) {
    skillPath = join(pluginDir, "skills", "kanban-code", "SKILL.md");
    writeAtomic(skillPath, readFileSync(skillSource, "utf-8"));
  }

  // rush builds claude's arguments itself: the wrapper adds Kanban's. On a
  // machine the app points rush at this file.
  writeRushClaudeWrapper();

  // NOTE: Codex hooks are intentionally NOT installed here. Codex 0.134.0 gates
  // command hooks behind an interactive trust prompt that --dangerously-bypass-
  // hook-trust does not reliably suppress in the inline TUI, which hangs the
  // headless session on a modal. Codex agents are instead mirrored to Slack via
  // their rollout transcript (see findCodexRollout / formatCodexRolloutLines in
  // the bridge), and steered via tmux paste, so no Codex hooks are needed.
  // installCodexHooks() remains available for when Codex honors trust bypass.

  return { settingsPath, hookScriptPath, statuslinePath, permissionHookPath, pluginDir, skillPath, events: HOOK_EVENTS };
}

/// A script rush runs in place of claude: it starts `bin` with Kanban's
/// per-launch settings and plugin, and with whatever rush passes. The app
/// writes the same content for `claude` (KanbanClaudeSettings.swift).
/// Rewritten only when its content changed.
export function writeRushClaudeWrapper(bin = "claude"): string {
  // The absolute path, so a host rush restarts from a bare PATH finds it.
  bin = bin.includes("/") ? bin : (onPath(bin) ?? bin);
  const path = join(kanbanHome(), "rush", "claude-wrapper.sh");
  const quote = (s: string) => `'${s.replaceAll("'", `'\\''`)}'`;
  const content = `#!/bin/sh\n# Written by Kanban Code: claude with Kanban's settings and plugin, for rush.\nexec ${[bin, ...kanbanClaudeLaunchArgs(), "--allow-dangerously-skip-permissions"].map(quote).join(" ")} "$@"\n`;
  if (!existsSync(path) || readFileSync(path, "utf-8") !== content) {
    mkdirSync(join(kanbanHome(), "rush"), { recursive: true });
    writeFileSync(path, content);
  }
  chmodSync(path, 0o755);
  return path;
}

function onPath(name: string): string | undefined {
  for (const dir of (process.env.PATH ?? "").split(":")) {
    if (!dir) continue;
    const candidate = join(dir, name);
    try {
      accessSync(candidate, constants.X_OK);
      return candidate;
    } catch {
      // not here
    }
  }
  return undefined;
}

/// The args that give a Kanban-started claude its settings and plugin.
export function kanbanClaudeLaunchArgs(): string[] {
  return ["--settings", kanbanClaudeSettingsPath(), "--plugin-dir", kanbanClaudePluginDir()];
}

export interface InstallCodexHooksOptions {
  hooksPath?: string;
  hookScriptPath?: string;
}

/// Install Codex hooks (~/.codex/hooks.json) pointing at the shared hook.sh.
/// Idempotent and additive: preserves any other registered hooks for each event.
export function installCodexHooks(opts: InstallCodexHooksOptions = {}): { hooksPath: string; events: string[] } {
  const hooksPath = opts.hooksPath ?? codexHooksPath();
  const hookScriptPath = opts.hookScriptPath ?? defaultHookScriptPath();
  deployScript(hookScriptPath, HOOK_SCRIPT);

  // Codex's hooks.json nests events under a top-level "hooks" key (mirrors the
  // config.toml [hooks] table); without the wrapper Codex ignores the file.
  const root = readJson(hooksPath);
  const hooks = (root.hooks ?? {}) as Record<string, any[]>;
  const hookEntry = { type: "command", command: hookScriptPath };
  for (const event of CODEX_HOOK_EVENTS) {
    const groups: any[] = Array.isArray(hooks[event]) ? hooks[event] : [];
    const present = groups.some((g) => (g?.hooks ?? []).some((h: any) => h?.command === hookScriptPath));
    if (!present) {
      if (groups.length === 0) groups.push({ hooks: [hookEntry] });
      else groups[0].hooks = [...(groups[0].hooks ?? []), hookEntry];
    }
    hooks[event] = groups;
  }
  root.hooks = hooks;

  mkdirSync(dirname(hooksPath), { recursive: true });
  writeFileSync(hooksPath, sortedStringify(root));
  return { hooksPath, events: CODEX_HOOK_EVENTS };
}

/// True if the per-launch Claude settings call our hook script for every
/// required event.
export function areHooksInstalled(settingsPath?: string, hookScriptPath?: string): boolean {
  const root = readJson(settingsPath ?? kanbanClaudeSettingsPath());
  const hooks = (root.hooks ?? {}) as Record<string, any[]>;
  const path = hookScriptPath ?? defaultHookScriptPath();
  return HOOK_EVENTS.every((event) =>
    (hooks[event] ?? []).some((g: any) => (g?.hooks ?? []).some((h: any) => h?.command === path))
  );
}
