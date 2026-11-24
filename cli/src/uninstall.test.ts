import { test, describe, beforeEach, afterEach } from "node:test";
import { strict as assert } from "node:assert";
import { existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { formatPlan, planUninstall, runUninstall, stripKanbanHooks } from "./uninstall.js";

describe("kanban uninstall (temp home)", () => {
  let home: string;
  let kh: string;
  let ran: string[][];

  const write = (path: string, content: string) => {
    mkdirSync(join(path, ".."), { recursive: true });
    writeFileSync(path, content);
  };
  const plan = (extra: object = {}) =>
    planUninstall({ home, hasTmux: true, platform: "darwin", appBundles: [join(home, "Apps", "KanbanCode.app")], ...extra });
  const run = (steps: ReturnType<typeof plan>, confirm: (q: string) => boolean = () => true) =>
    runUninstall(steps, { confirm, run: (argv) => void ran.push(argv) });

  beforeEach(() => {
    home = mkdtempSync(join(tmpdir(), "kanban-uninstall-"));
    kh = join(home, ".kanban-code");
    ran = [];
    write(
      join(kh, "links.json"),
      JSON.stringify({
        links: [
          { id: "c1", tmuxLink: { sessionName: "card-one", extraSessions: ["card-one-sh"] }, worktreeLink: { path: join(home, "repo", ".claude", "worktrees", "w1") } },
          { id: "c2", tmuxLink: { sessionName: "rush-abcd1234" } },
        ],
      })
    );
    mkdirSync(join(home, "repo", ".claude", "worktrees", "w1"), { recursive: true });
    write(join(kh, "hook.sh"), "#!/bin/sh\n");
  });
  afterEach(() => rmSync(home, { recursive: true, force: true }));

  test("removes Kanban's own files and the app's sessions", () => {
    write(join(home, ".local", "bin", "kanban"), '#!/bin/sh\nexec node "/src/kanban-code/cli/dist/kanban.js" "$@"\n');
    write(join(home, ".local", "bin", "kv"), '#!/bin/sh\nexec node "/src/kanban-code/cli/dist/kv.js" "$@"\n');
    mkdirSync(join(home, ".claude", "skills"), { recursive: true });
    symlinkSync("/src/kanban-code/.claude/skills/kanban-code", join(home, ".claude", "skills", "kanban-code"));
    mkdirSync(join(home, ".config", "rush", "plugins", "kanban-vault"), { recursive: true });
    mkdirSync(join(home, "Apps", "KanbanCode.app"), { recursive: true });

    const report = run(plan());
    assert.deepEqual(report.failed, []);
    for (const gone of [kh, ".local/bin/kanban", ".local/bin/kv", ".claude/skills/kanban-code", ".config/rush/plugins/kanban-vault", "Apps/KanbanCode.app"]) {
      assert.ok(!existsSync(gone.startsWith("/") ? gone : join(home, gone)), `${gone} removed`);
    }
    assert.deepEqual(ran, [
      ["tmux", "kill-session", "-t", "card-one"],
      ["tmux", "kill-session", "-t", "card-one-sh"],
      ["defaults", "delete", "com.kanban-code.app"],
    ]);
  });

  test("leaves what is not Kanban's alone", () => {
    write(join(home, ".local", "bin", "kanban"), "#!/bin/sh\necho some other kanban\n");
    mkdirSync(join(home, ".claude", "skills"), { recursive: true });
    symlinkSync("/elsewhere/my-skill", join(home, ".claude", "skills", "kanban-code"));
    write(join(home, ".claude", "settings.json"), JSON.stringify({ model: "opus", cleanupPeriodDays: 99999 }));

    run(plan());
    assert.ok(existsSync(join(home, ".local", "bin", "kanban")));
    assert.ok(lstatSync(join(home, ".claude", "skills", "kanban-code")).isSymbolicLink(), "a skill link of someone else's stays");
    assert.equal(
      readFileSync(join(home, ".claude", "settings.json"), "utf-8"),
      JSON.stringify({ model: "opus", cleanupPeriodDays: 99999 }),
      "cleanupPeriodDays the user set stays"
    );
  });

  test("never deletes worktrees or Claude's transcripts, and lists them", () => {
    mkdirSync(join(home, ".claude", "projects", "p"), { recursive: true });
    const steps = plan();
    const text = formatPlan(steps);
    assert.match(text, /card worktree \(your work\).*w1/);
    assert.match(text, /Claude's own session transcripts/);
    assert.match(text, /ssh <machine> 'kanban uninstall --yes'/);
    run(steps);
    assert.ok(existsSync(join(home, "repo", ".claude", "worktrees", "w1")));
    assert.ok(existsSync(join(home, ".claude", "projects", "p")));
  });

  test("removes only Kanban's entries from other tools' settings", () => {
    const other = { type: "command", command: "/usr/local/bin/other.sh" };
    const ours = { type: "command", command: join(kh, "vault-hook.sh") };
    write(join(home, ".codex", "hooks.json"), JSON.stringify({ hooks: { PreToolUse: [{ matcher: "Bash", hooks: [ours, other] }], Stop: [{ hooks: [ours] }] } }));
    write(join(home, ".gemini", "settings.json"), JSON.stringify({ theme: "x", hooks: { AfterAgent: [{ matcher: "", hooks: [{ type: "command", command: join(kh, "hook.sh") }] }] } }));
    write(join(kh, "global-opt-ins.json"), JSON.stringify({ cleanupPeriodDays: true }));
    write(join(home, ".claude", "settings.json"), JSON.stringify({ model: "opus", cleanupPeriodDays: 99999 }));

    run(plan());
    assert.deepEqual(JSON.parse(readFileSync(join(home, ".codex", "hooks.json"), "utf-8")), {
      hooks: { PreToolUse: [{ matcher: "Bash", hooks: [other] }] },
    });
    assert.deepEqual(JSON.parse(readFileSync(join(home, ".gemini", "settings.json"), "utf-8")), { theme: "x", hooks: {} });
    assert.deepEqual(JSON.parse(readFileSync(join(home, ".claude", "settings.json"), "utf-8")), { model: "opus" });
  });

  test("asks separately before the app and the Keychain key, and a dry run changes nothing", () => {
    mkdirSync(join(home, "Apps", "KanbanCode.app"), { recursive: true });
    const steps = plan({ keychain: true });
    assert.ok(steps.some((s) => s.kind === "run" && s.argv[0] === "security"));

    const dry = runUninstall(steps, { dryRun: true, run: (argv) => void ran.push(argv) });
    assert.ok(dry.done.length > 0);
    assert.ok(existsSync(kh) && existsSync(join(home, "Apps", "KanbanCode.app")));
    assert.deepEqual(ran, []);

    const report = run(steps, () => false);
    assert.ok(existsSync(join(home, "Apps", "KanbanCode.app")), "app kept when declined");
    assert.ok(!ran.some((argv) => argv[0] === "security"), "Keychain key kept when declined");
    assert.equal(report.skipped.length, 2);
    assert.ok(!existsSync(kh));
  });

  test("stripKanbanHooks drops emptied groups and events", () => {
    const hooks: any = { Stop: [{ hooks: [{ command: "/h/.kanban-code/hook.sh" }] }], Other: [{ hooks: [{ command: "/x" }] }] };
    assert.equal(stripKanbanHooks(hooks), 1);
    assert.deepEqual(hooks, { Other: [{ hooks: [{ command: "/x" }] }] });
  });
});
