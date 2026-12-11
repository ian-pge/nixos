import { resolve } from "node:path";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

// Submits every command and file change to the notch. Through pi-acp, each
// confirmation becomes an ACP permission request: the notch answers it from
// the same rules as Gemini's (Antigravity's settings.json), and shows its card
// only for what they ask about. Esc or "No" blocks the tool. The title names
// the tool, the message holds the command or the file's absolute path.
const subjects: Record<string, (input: Record<string, unknown>, cwd: string) => string> = {
  bash: (input) => String(input.command ?? ""),
  write: (input, cwd) => resolve(cwd, String(input.path ?? "")),
  edit: (input, cwd) => resolve(cwd, String(input.path ?? "")),
};

export default function (pi: ExtensionAPI) {
  pi.on("tool_call", async (event, ctx) => {
    const subject = subjects[event.toolName];
    if (!subject) return undefined;
    if (!ctx.hasUI) return { block: true, reason: "No one can confirm this action." };
    const input = event.input as Record<string, unknown>;
    if (await ctx.ui.confirm(event.toolName, subject(input, ctx.cwd))) return undefined;
    return { block: true, reason: "The user refused this action." };
  });
}
