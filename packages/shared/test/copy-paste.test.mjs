// Copy/paste fidelity: placeholder numbering + restore, paste cleanup, device
// detection. Run with: npm test -w @deepconsol/shared
import { test } from "node:test";
import assert from "node:assert/strict";
import { sanitize } from "../dist/sanitizer.js";
import { restorePlaceholders } from "../dist/placeholders.js";
import { normalizePaste, describePasteChanges } from "../dist/paste.js";
import { detectDeviceContext, matchPrompt, isIdlePrompt, isCliError } from "../dist/device.js";

// ── Placeholder numbering across calls (seed) ──────────────────────────────
test("seeded sanitize keeps aliases stable and continues numbering", () => {
  const a = sanitize("route 203.0.113.7 via 198.51.100.1");
  assert.equal(a.sanitized, "route IP_001 via IP_002");
  assert.deepEqual(a.aliases, { IP_001: "203.0.113.7", IP_002: "198.51.100.1" });

  // Second message: a known IP keeps its alias, a new one gets IP_003 (not IP_001).
  const b = sanitize("ping 198.51.100.1 and 192.0.2.44", {}, undefined);
  assert.equal(b.sanitized, "ping IP_001 and IP_002", "unseeded: numbering restarts (old behaviour)");
  const c = sanitize("ping 198.51.100.1 and 192.0.2.44", { seed: { pseudonymMap: a.pseudonymMap, aliases: a.aliases } });
  assert.equal(c.sanitized, "ping IP_002 and IP_003");
  assert.equal(c.aliases.IP_003, "192.0.2.44");
  assert.equal(c.aliases.IP_001, "203.0.113.7", "seed entries are carried forward");
});

test("seed numbering is per prefix and covers hostnames and custom rules", () => {
  const first = sanitize("core1.example.net 203.0.113.7");
  const next = sanitize("edge9.example.net 203.0.113.9", { seed: first });
  assert.match(next.sanitized, /^HOST_002 IP_002$/);
  assert.equal(next.aliases.HOST_002, "edge9.example.net");
  const overlay = { disabledBuiltins: [], customRules: [
    { id: "a", label: "Customer", match_type: "exact", value: "AcmeCorp", action: "pseudonymize", alias_prefix: "CUST", case_insensitive: false, enabled: true },
    { id: "b", label: "Customer2", match_type: "exact", value: "Globex", action: "pseudonymize", alias_prefix: "CUST", case_insensitive: false, enabled: true },
  ] };
  const r = sanitize("AcmeCorp and Globex", {}, overlay);
  assert.equal(r.sanitized, "CUST_001 and CUST_002", "two rules sharing a prefix no longer both produce CUST_001");
  assert.equal(r.aliases.CUST_002, "Globex");
});

test("aliases keep the original spelling (case) for restore", () => {
  const r = sanitize("mac AA:BB:CC:DD:EE:FF");
  assert.equal(r.aliases.MAC_001, "AA:BB:CC:DD:EE:FF");
});

// ── Restore ────────────────────────────────────────────────────────────────
test("restore swaps placeholders back, keeping prefix lengths and punctuation", () => {
  const s = sanitize("82.148.96.0/19 via 164.113.219.18 on core1.example.net");
  assert.equal(s.sanitized, "IP_001/19 via IP_002 on HOST_001");
  const ai = "show route IP_001/19 exact\nping IP_002 source IP_001\nssh HOST_001";
  const r = restorePlaceholders(ai, s.aliases);
  assert.equal(r.text, "show route 82.148.96.0/19 exact\nping 164.113.219.18 source 82.148.96.0\nssh core1.example.net");
  assert.deepEqual(r.replaced.map((x) => x.alias), ["IP_001", "IP_002", "HOST_001"]);
  assert.deepEqual(r.unresolved, []);
});

test("screenshot case: 'show route IP_001 exact' gets the real address", () => {
  const s = sanitize("trace to 82.148.96.1 fails");
  const r = restorePlaceholders("show route IP_001 exact\nshow configuration routing-options static route IP_001", s.aliases);
  assert.equal(r.text, "show route 82.148.96.1 exact\nshow configuration routing-options static route 82.148.96.1");
});

test("unknown placeholders and redactions are reported, never guessed", () => {
  const s = sanitize("203.0.113.7");
  const r = restorePlaceholders("ping IP_001; ping IP_009; vlan VLAN_IP_001; set password [REDACTED]; key [REDACTED:API_KEY]", s.aliases);
  assert.equal(r.text, "ping 203.0.113.7; ping IP_009; vlan VLAN_IP_001; set password [REDACTED]; key [REDACTED:API_KEY]");
  assert.deepEqual(r.unresolved, ["IP_009"], "IP_009 is a built-in prefix with no value; VLAN_IP_001 isn't a placeholder");
  assert.deepEqual(r.redacted, ["[REDACTED]", "[REDACTED:API_KEY]"]);
});

test("restore with an empty map changes nothing", () => {
  const r = restorePlaceholders("show route IP_001", {});
  assert.equal(r.text, "show route IP_001");
  assert.deepEqual(r.unresolved, ["IP_001"]);
});

// ── Paste normalisation ────────────────────────────────────────────────────
test("paste: NBSP, smart quotes, dashes, zero-width, tabs, trailing spaces, CRLF", () => {
  const n = normalizePaste("show route  \r\nset description “uplink”​\r\nshow\tinterfaces –terse\r\n");
  assert.deepEqual(n.lines, ["show route", 'set description "uplink"', "show interfaces -terse"]);
  assert.equal(n.endsWithNewline, true);
  assert.equal(n.changes.nonBreakingSpaces, 1);
  assert.equal(n.changes.smartQuotes, 2);
  assert.equal(n.changes.zeroWidth, 1);
  assert.equal(n.changes.tabs, 1);
  assert.equal(n.changes.dashes, 1);
  assert.equal(n.changes.trailingWhitespace, 1);
  assert.match(describePasteChanges(n.changes), /1 non-breaking space, 2 smart quotes/);
});

test("paste: plain single line is untouched; trailing blank lines dropped", () => {
  const n = normalizePaste("show version");
  assert.deepEqual(n.lines, ["show version"]);
  assert.equal(n.endsWithNewline, false);
  assert.equal(n.changeCount, 0);
  assert.deepEqual(normalizePaste("a\nb\n\n\n").lines, ["a", "b"]);
});

// ── Device detection ───────────────────────────────────────────────────────
test("prompts: vendor and mode", () => {
  const cases = [
    ["rviews@rviews-vm> ", "junos", "operational"],
    ["admin@mx1# ", "junos", "configuration"],
    ["{master:0}admin@ex1> show version", "junos", "operational"],
    ["Router>", "cisco-ios", "user"],
    ["Router#", "cisco-ios", "privileged"],
    ["Router(config-if)#", "cisco-ios", "configuration"],
    ["RP/0/RSP0/CPU0:pe1#", "cisco-iosxr", "privileged"],
    ["RP/0/RSP0/CPU0:pe1(config)#", "cisco-iosxr", "configuration"],
    ["<HUAWEI>", "huawei-vrp", "user"],
    ["[~HUAWEI-GigabitEthernet0/0/1]", "huawei-vrp", "configuration"],
    ["A:sr1# ", "nokia-sros", "operational"],
    ["*A:sr1>config# ", "nokia-sros", "configuration"],
    ["noc@jump01:~$ ", "linux", "shell"],
  ];
  for (const [line, vendor, mode] of cases) {
    const m = matchPrompt(line);
    assert.ok(m, `no match for ${line}`);
    assert.equal(m.vendor, vendor, line);
    assert.equal(m.mode, mode, line);
  }
  for (const out of ["82.148.96.0/19     *[BGP/170] 00:57:23", "+ = Active Route, - = Last Active, * = Both", "  AS path: 174 8781 I", ""]) {
    assert.equal(matchPrompt(out), null, `output line misread as prompt: ${out}`);
  }
  assert.equal(isIdlePrompt("rviews@rviews-vm> "), true);
  assert.equal(isIdlePrompt("rviews@rviews-vm> show route"), false);
});

test("errors: common CLI error lines", () => {
  for (const e of [
    "syntax error, expecting <command>.",
    "error: syntax error, expecting [Enter]: exact",
    "% Invalid input detected at '^' marker.",
    "% Incomplete command.",
    "Error: Unrecognized command found at '^' position.",
    "MINOR: CLI Command not allowed for this user.",
    "bash: foo: command not found",
  ]) assert.equal(isCliError(e), true, e);
  for (const ok of ["82.148.96.0/19 *[BGP/170]", "Interface ge-0/0/0 is up", "0 errors, 0 drops"]) {
    assert.equal(isCliError(ok), false, ok);
  }
});

test("screenshot case: Junos operational, restricted commands failing", () => {
  const screen = [
    "[deepconsol] connected",
    "small.inet.0: 123052 destinations, 123054 routes (123052 active, 0 holddown, 0 hidden)",
    "82.148.96.0/19     *[BGP/170] 00:57:23, MED 150960, localpref 100, from 164.113.211.8",
    "rviews@rviews-vm> show route 82.148.96.1",
    "82.148.96.0/19     *[BGP/170] 00:57:23",
    "rviews@rviews-vm> show route IP_001 exact",
    "error: syntax error, expecting [Enter]: exact",
    "rviews@rviews-vm> show configuration",
    "                   ^",
    "syntax error, expecting <command>.",
    "rviews@rviews-vm> ",
  ].join("\n");
  const ctx = detectDeviceContext(screen);
  assert.equal(ctx.vendor, "junos");
  assert.equal(ctx.mode, "operational");
  assert.deepEqual(ctx.recentCommands, [
    { command: "show route 82.148.96.1" },
    { command: "show route IP_001 exact", error: "error: syntax error, expecting [Enter]: exact" },
    { command: "show configuration", error: "syntax error, expecting <command>." },
  ]);
  assert.ok(!JSON.stringify(ctx).includes("rviews"), "username/hostname from the prompt are not included");
});

test("NX-OS / EOS are told apart from IOS by banner text", () => {
  assert.equal(detectDeviceContext("Cisco Nexus Operating System (NX-OS) Software\nsw1#").vendor, "cisco-nxos");
  assert.equal(detectDeviceContext("Arista Networks EOS\nleaf1>").vendor, "arista-eos");
  assert.equal(detectDeviceContext("no prompt here").vendor, "unknown");
});
