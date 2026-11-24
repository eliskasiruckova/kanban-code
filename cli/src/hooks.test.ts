import { test, describe, beforeEach, afterEach } from "node:test";
import { strict as assert } from "node:assert";
import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync, readFileSync, writeFileSync, statSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { installHooks, areHooksInstalled, kanbanClaudeLaunchArgs, HOOK_EVENTS } from "./hooks.js";

describe("hook installer (sandboxed)", () => {
  let home: string;
  let claudeDir: string;
  let globalSettings: string;

  beforeEach(() => {
    home = mkdtempSync(join(tmpdir(), "kanban-hooks-home-"));
    claudeDir = mkdtempSync(join(tmpdir(), "kanban-hooks-claude-"));
    globalSettings = join(claudeDir, "settings.json");
    process.env.KANBAN_CODE_HOME = home;
    process.env.CLAUDE_CONFIG_DIR = claudeDir;
  });
  afterEach(() => {
    delete process.env.KANBAN_CODE_HOME;
    delete process.env.CLAUDE_CONFIG_DIR;
    rmSync(home, { recursive: true, force: true });
    rmSync(claudeDir, { recursive: true, force: true });
  });

  test("writes the per-launch settings: every event, the permission hook and the statusline", () => {
    const r = installHooks({ skillSource: "/nonexistent" });
    assert.equal(r.settingsPath, join(home, "claude-settings.json"));
    const root = JSON.parse(readFileSync(r.settingsPath, "utf-8"));
    for (const event of HOOK_EVENTS) {
      assert.deepEqual(root.hooks[event], [{ matcher: "", hooks: [{ type: "command", command: join(home, "hook.sh") }] }]);
    }
    assert.deepEqual(root.hooks.PermissionRequest, [
      { matcher: "", hooks: [{ type: "command", command: join(home, "permission-hook.sh") }] },
    ]);
    assert.deepEqual(root.statusLine, { type: "command", command: join(home, "statusline.sh") });
    assert.equal(root.cleanupPeriodDays, 99999);
    assert.equal(root.skipDangerousModePermissionPrompt, undefined);
    assert.equal(root.hooks.PreToolUse, undefined, "no vault hook without its script");
    assert.ok(areHooksInstalled());
    for (const script of [r.hookScriptPath, r.statuslinePath, r.permissionHookPath]) {
      assert.ok(statSync(script).mode & 0o111, `${script} executable`);
    }
  });

  test("never touches the user's own Claude settings", () => {
    writeFileSync(globalSettings, JSON.stringify({ model: "opus" }));
    installHooks({ skillSource: "/nonexistent" });
    assert.equal(readFileSync(globalSettings, "utf-8"), JSON.stringify({ model: "opus" }));
    rmSync(globalSettings);
    installHooks({ skillSource: "/nonexistent" });
    assert.ok(!existsSync(globalSettings));
  });

  test("lists the vault hook once the app has deployed its script", () => {
    writeFileSync(join(home, "vault-hook.sh"), "#!/bin/sh\n");
    const r = installHooks({ skillSource: "/nonexistent" });
    const root = JSON.parse(readFileSync(r.settingsPath, "utf-8"));
    assert.deepEqual(root.hooks.PreToolUse, [
      { matcher: "Bash", hooks: [{ type: "command", command: join(home, "vault-hook.sh"), timeout: 900 }] },
    ]);
  });

  test("keeps skipping the bypass warning once a machine asked for it", () => {
    installHooks({ skillSource: "/nonexistent", skipDangerousPrompt: true });
    const r = installHooks({ skillSource: "/nonexistent" });
    assert.equal(JSON.parse(readFileSync(r.settingsPath, "utf-8")).skipDangerousModePermissionPrompt, true);
  });

  test("puts the kanban-code skill in the per-launch plugin", () => {
    const source = join(home, "SKILL.src.md");
    writeFileSync(source, "---\nname: kanban-code\n---\nhi\n");
    const r = installHooks({ skillSource: source });
    assert.equal(r.skillPath, join(home, "claude-plugin", "skills", "kanban-code", "SKILL.md"));
    assert.equal(readFileSync(r.skillPath!, "utf-8"), "---\nname: kanban-code\n---\nhi\n");
    const manifest = JSON.parse(readFileSync(join(home, "claude-plugin", ".claude-plugin", "plugin.json"), "utf-8"));
    assert.equal(manifest.name, "kanban-code");
    assert.deepEqual(kanbanClaudeLaunchArgs(), [
      "--settings", join(home, "claude-settings.json"),
      "--plugin-dir", join(home, "claude-plugin"),
    ]);
  });

  test("is idempotent", () => {
    const first = installHooks({ skillSource: "/nonexistent" });
    const before = readFileSync(first.settingsPath, "utf-8");
    installHooks({ skillSource: "/nonexistent" });
    assert.equal(readFileSync(first.settingsPath, "utf-8"), before);
  });
});

describe("permission hook", () => {
  let home: string;
  let script: string;
  beforeEach(() => {
    home = mkdtempSync(join(tmpdir(), "kanban-perm-"));
    process.env.KANBAN_CODE_HOME = home;
    script = installHooks({ skillSource: "/nonexistent" }).permissionHookPath;
  });
  afterEach(() => {
    delete process.env.KANBAN_CODE_HOME;
    rmSync(home, { recursive: true, force: true });
  });

  const answer = (input: object) => execFileSync(script, { input: JSON.stringify(input), encoding: "utf-8" });

  test("allows a tool only in bypass mode", () => {
    assert.match(answer({ tool_name: "Bash", permission_mode: "bypassPermissions" }), /"behavior":"allow"/);
  });

  test("lets every other mode ask the user", () => {
    for (const mode of ["default", "manual", "acceptEdits", "auto", "plan", "dontAsk"]) {
      assert.equal(answer({ tool_name: "Bash", permission_mode: mode }), "", mode);
    }
    assert.equal(answer({ tool_name: "Bash" }), "");
  });

  test("leaves questions and plan approvals to the user even in bypass", () => {
    for (const tool of ["AskUserQuestion", "ExitPlanMode"]) {
      assert.equal(answer({ tool_name: tool, permission_mode: "bypassPermissions" }), "", tool);
    }
  });
});

describe("hook script records the permission mode", () => {
  let home: string;
  beforeEach(() => {
    home = mkdtempSync(join(tmpdir(), "kanban-hooks-mode-"));
    process.env.KANBAN_CODE_HOME = home;
    process.env.CLAUDE_CONFIG_DIR = home;
  });
  afterEach(() => {
    delete process.env.KANBAN_CODE_HOME;
    delete process.env.CLAUDE_CONFIG_DIR;
    rmSync(home, { recursive: true, force: true });
  });

  function run(payload: string): void {
    execFileSync(join(home, "hook.sh"), [], { input: payload, env: { ...process.env, KANBAN_CODE_HOME: home, KANBAN_SESSION_ID: "" } });
  }

  test("adds permissionMode when the payload has one, and only then", () => {
    installHooks({ skillSource: "/nonexistent" });
    run('{"session_id":"abc","hook_event_name":"Stop","transcript_path":"/t.jsonl","permission_mode":"acceptEdits"}');
    run('{"session_id":"abc","hook_event_name":"Stop","transcript_path":"/t.jsonl"}');
    const [withMode, without] = readFileSync(join(home, "hook-events.jsonl"), "utf-8").trim().split("\n").map((l) => JSON.parse(l));
    assert.equal(withMode.permissionMode, "acceptEdits");
    assert.equal(withMode.event, "Stop");
    assert.equal(without.permissionMode, undefined);
    assert.equal(without.sessionId, "abc");
  });
});
