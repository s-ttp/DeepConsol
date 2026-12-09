/**
 * Prompt block describing the engineer's active terminal (platform, CLI mode,
 * recent commands and their errors), so the AI suggests commands that fit the
 * device and the login's permissions. Input comes from the browser, already
 * sanitized; `clean` sanitizes again with the server's rules.
 */

export interface DeviceContextInput {
  protocol?: "ssh" | "telnet";
  vendor: string;
  mode: string;
  recent_commands: Array<{ command: string; error?: string }>;
}

const VENDOR_NAMES: Record<string, string> = {
  junos: "Juniper Junos",
  "cisco-ios": "Cisco IOS / IOS-XE",
  "cisco-iosxr": "Cisco IOS XR",
  "cisco-nxos": "Cisco NX-OS",
  "arista-eos": "Arista EOS",
  "huawei-vrp": "Huawei VRP",
  "nokia-sros": "Nokia SR OS",
  linux: "Linux shell",
  unknown: "unknown",
};

/** Prompt block describing the engineer's terminal, or null if there's nothing useful. */
export function buildDeviceContextBlock(
  dc: DeviceContextInput | undefined,
  clean: (s: string) => string
): string | null {
  if (!dc || dc.vendor === "unknown") return null;
  const oneLine = (s: string): string => clean(s).replace(/[\r\n`]+/g, " ").replace(/\s+/g, " ").trim();
  const lines = [
    "Terminal context (detected by DeepConsol from the engineer's active session; sanitized):",
    `- Platform: ${VENDOR_NAMES[dc.vendor] ?? dc.vendor}${dc.protocol ? ` over ${dc.protocol.toUpperCase()}` : ""}`,
    `- CLI mode: ${dc.mode}`,
  ];
  if (dc.recent_commands.length) {
    lines.push("- Recent commands (oldest first):");
    for (const c of dc.recent_commands) {
      lines.push(`  - \`${oneLine(c.command)}\` → ${c.error ? `error: ${oneLine(c.error)}` : "ok"}`);
    }
  }
  lines.push(
    "Give commands for this platform and CLI mode. If commands that are valid on this platform failed with a " +
      "syntax or permission error, the login is probably restricted (for example a looking-glass or read-only " +
      "account): don't suggest them again; suggest alternatives that fit what has worked."
  );
  return lines.join("\n");
}
