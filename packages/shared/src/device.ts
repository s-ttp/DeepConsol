/**
 * Recognise the device CLI from what the terminal is showing, so the AI can
 * suggest commands for the right platform and privilege level, and so pasted
 * multi-line input can wait for the device prompt between lines.
 *
 * Input is plain rendered screen text (no ANSI codes). Output deliberately
 * excludes the prompt itself, which contains the username and hostname.
 */

export type DeviceVendor =
  | "junos"
  | "cisco-ios"
  | "cisco-iosxr"
  | "cisco-nxos"
  | "arista-eos"
  | "huawei-vrp"
  | "nokia-sros"
  | "linux"
  | "unknown";

export type DeviceMode = "operational" | "user" | "privileged" | "configuration" | "shell" | "unknown";

export interface PromptMatch {
  vendor: DeviceVendor;
  mode: DeviceMode;
  /** Whatever was typed after the prompt on this line. */
  command: string;
}

export interface DeviceContext {
  vendor: DeviceVendor;
  mode: DeviceMode;
  /** Last commands entered at the prompt (oldest first), with the error they produced, if any. */
  recentCommands: Array<{ command: string; error?: string }>;
}

interface PromptPattern {
  vendor: DeviceVendor;
  re: RegExp;
  mode: (m: RegExpExecArray) => DeviceMode;
  command: (m: RegExpExecArray) => string;
}

// Order matters: specific patterns before the generic IOS-style one.
const PROMPTS: PromptPattern[] = [
  {
    // RP/0/RSP0/CPU0:router#  or  RP/0/RSP0/CPU0:router(config)#
    vendor: "cisco-iosxr",
    re: /^(RP\/\d+\/[\w]+\/CPU\d+:[\w.-]+)(\(config[^)]*\))?#\s?(.*)$/,
    mode: (m) => (m[2] ? "configuration" : "privileged"),
    command: (m) => m[3],
  },
  {
    // A:router#  *A:admin@router#  A:router>config#  [/]\nA:admin@router#
    vendor: "nokia-sros",
    re: /^\*?[AB]:([\w.@-]+)((?:>[\w-]+)*)#\s?(.*)$/,
    mode: (m) => (m[2].startsWith(">config") ? "configuration" : "operational"),
    command: (m) => m[3],
  },
  {
    // user@router>  user@router#  {master:0}user@router>  user@router%  (shell)
    vendor: "junos",
    re: /^(?:\{[\w:-]+\}\s*)?[\w.-]+@[\w.-]+([>#%])\s?(.*)$/,
    mode: (m) => (m[1] === ">" ? "operational" : m[1] === "#" ? "configuration" : "shell"),
    command: (m) => m[2],
  },
  {
    // <HUAWEI>  [HUAWEI]  [~HUAWEI-GigabitEthernet0/0/1]
    vendor: "huawei-vrp",
    re: /^(<[\w.-]+>|\[[~*]?[\w.-]+(?:-[\w./:-]+)?\])\s?(.*)$/,
    mode: (m) => (m[1].startsWith("<") ? "user" : "configuration"),
    command: (m) => m[2],
  },
  {
    // user@host:~$  root@host:/etc#
    vendor: "linux",
    re: /^[\w.-]+@[\w.-]+:\S*[$#]\s?(.*)$/,
    mode: () => "shell",
    command: (m) => m[1],
  },
  {
    // router>  router#  router(config-if)#   (IOS / IOS-XE / NX-OS / EOS)
    vendor: "cisco-ios",
    re: /^([A-Za-z][\w.-]*)(\(config[^)]*\))?([>#])\s?(.*)$/,
    mode: (m) => (m[2] ? "configuration" : m[3] === "#" ? "privileged" : "user"),
    command: (m) => m[4],
  },
];

/** If `line` starts with a recognised device prompt, describe it. */
export function matchPrompt(line: string): PromptMatch | null {
  const l = line.trimEnd();
  for (const p of PROMPTS) {
    const m = p.re.exec(l);
    if (m) return { vendor: p.vendor, mode: p.mode(m), command: p.command(m).trim() };
  }
  return null;
}

/** True if `line` is a prompt with nothing typed after it (the device is waiting for input). */
export function isIdlePrompt(line: string): boolean {
  const m = matchPrompt(line);
  return m !== null && m.command === "";
}

const CLI_ERROR =
  /(syntax error|unknown command|invalid input|incomplete command|ambiguous command|unrecognized command|bad command|not allowed|not authorized|authorization failed|permission denied|command not found|^error:|^%\s*error|^%\s*invalid)/i;

/** True if an output line looks like a CLI error message. */
export function isCliError(line: string): boolean {
  return CLI_ERROR.test(line.trim());
}

/**
 * Work out vendor, mode and recent commands from the last screenful(s) of
 * terminal text (oldest line first). Returns vendor "unknown" if no prompt is
 * recognised.
 */
export function detectDeviceContext(screen: string, maxCommands = 5): DeviceContext {
  const lines = screen.split(/\r?\n/);
  let last: PromptMatch | null = null;
  const commands: Array<{ command: string; error?: string }> = [];
  let current: { command: string; error?: string } | null = null;
  for (const line of lines) {
    // DeepConsol's own status lines ("[deepconsol] connected") aren't device output.
    if (line.startsWith("[deepconsol]")) continue;
    const p = matchPrompt(line);
    if (p) {
      last = p;
      current = p.command ? { command: p.command.slice(0, 200) } : null;
      if (current) commands.push(current);
      continue;
    }
    if (current && !current.error && isCliError(line)) current.error = line.trim().slice(0, 160);
  }
  let vendor: DeviceVendor = last?.vendor ?? "unknown";
  if (vendor === "cisco-ios") {
    if (/NX-OS|Nexus/i.test(screen)) vendor = "cisco-nxos";
    else if (/Arista|\bEOS\b/.test(screen)) vendor = "arista-eos";
  }
  return { vendor, mode: last?.mode ?? "unknown", recentCommands: commands.slice(-maxCommands) };
}

export const DEVICE_VENDOR_LABELS: Record<DeviceVendor, string> = {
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
