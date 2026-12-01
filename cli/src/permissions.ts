/// How much a Kanban-started session may do without asking. Mirrors the Swift
/// PermissionLevel. A session starts in its level and, for Claude, can move
/// between ask, acceptEdits and auto with Shift+Tab. Bypass is reached only
/// by starting in it: the flag that keeps it in the cycle
/// (`--allow-dangerously-skip-permissions`) makes every session show the
/// bypass warning at startup, whatever its level.
export type PermissionLevel = "ask" | "acceptEdits" | "auto" | "bypass";

export const PERMISSION_LEVELS: readonly PermissionLevel[] = ["ask", "acceptEdits", "auto", "bypass"] as const;

export const DEFAULT_PERMISSION_LEVEL: PermissionLevel = "auto";

export function isPermissionLevel(v: unknown): v is PermissionLevel {
  return typeof v === "string" && (PERMISSION_LEVELS as readonly string[]).includes(v);
}

/// The level a `--permission-mode` option names, or an error naming the choices.
export function parsePermissionLevel(v: unknown): PermissionLevel {
  if (isPermissionLevel(v)) return v;
  throw new Error(`permission level must be one of ${PERMISSION_LEVELS.join(", ")}, not ${JSON.stringify(v)}`);
}

/// Claude Code's --permission-mode value (also what rush takes).
export function claudePermissionMode(level: PermissionLevel): string {
  switch (level) {
    case "ask":
      return "manual";
    case "acceptEdits":
      return "acceptEdits";
    case "auto":
      return "auto";
    case "bypass":
      return "bypassPermissions";
  }
}

/// Codex's approval flags for a level.
export function codexPermissionArgs(level: PermissionLevel): string[] {
  switch (level) {
    case "ask":
      return [];
    case "acceptEdits":
    case "auto":
      return ["--sandbox", "workspace-write", "--ask-for-approval", "on-request"];
    case "bypass":
      return ["--dangerously-bypass-approvals-and-sandbox"];
  }
}

/// Gemini CLI's approval flags for a level.
export function geminiPermissionArgs(level: PermissionLevel): string[] {
  switch (level) {
    case "ask":
      return ["--approval-mode", "default"];
    case "acceptEdits":
    case "auto":
      return ["--approval-mode", "auto_edit"];
    case "bypass":
      return ["--approval-mode", "yolo"];
  }
}
