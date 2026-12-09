/**
 * Clean text before it is typed into a device CLI.
 *
 * Text copied from chat, documents or web pages often carries characters that
 * look like plain ASCII but aren't: non-breaking spaces, "smart" quotes, en
 * dashes, zero-width characters. CLIs reject them, sometimes in confusing ways.
 * Tabs trigger command completion on network CLIs (Junos, IOS, VRP, …), so a
 * pasted tab can change what gets typed.
 */

export interface PasteChanges {
  nonBreakingSpaces: number;
  smartQuotes: number;
  dashes: number;
  zeroWidth: number;
  tabs: number;
  trailingWhitespace: number;
  ellipses: number;
}

export interface NormalizedPaste {
  /** The cleaned lines, without line terminators. */
  lines: string[];
  /** True if the original ended with a line break (the last line should be submitted). */
  endsWithNewline: boolean;
  changes: PasteChanges;
  /** Total number of characters/lines changed. */
  changeCount: number;
}

const RULES: Array<{ key: keyof PasteChanges; re: RegExp; to: string }> = [
  { key: "zeroWidth", re: /[​-‍⁠﻿]/g, to: "" },
  { key: "nonBreakingSpaces", re: /[  -   　]/g, to: " " },
  { key: "smartQuotes", re: /[‘’‚‛′]/g, to: "'" },
  { key: "smartQuotes", re: /[“”„‟″]/g, to: '"' },
  { key: "dashes", re: /[‐-―−]/g, to: "-" },
  { key: "ellipses", re: /…/g, to: "..." },
  { key: "tabs", re: /\t/g, to: " " },
];

export function normalizePaste(input: string): NormalizedPaste {
  const changes: PasteChanges = {
    nonBreakingSpaces: 0, smartQuotes: 0, dashes: 0, zeroWidth: 0, tabs: 0, trailingWhitespace: 0, ellipses: 0,
  };
  let text = input.replace(/\r\n?/g, "\n");
  for (const r of RULES) {
    text = text.replace(r.re, () => {
      changes[r.key] += 1;
      return r.to;
    });
  }
  const endsWithNewline = /\n$/.test(text);
  let lines = text.split("\n").map((l) => {
    const t = l.replace(/[ ]+$/, "");
    if (t !== l) changes.trailingWhitespace += 1;
    return t;
  });
  // Drop trailing empty lines (the final line break is reported separately).
  while (lines.length > 0 && lines[lines.length - 1] === "") lines = lines.slice(0, -1);
  const changeCount = Object.values(changes).reduce((a, b) => a + b, 0);
  return { lines, endsWithNewline, changes, changeCount };
}

/** Human-readable summary of what normalizePaste changed, e.g. "2 non-breaking spaces, 1 tab". */
export function describePasteChanges(c: PasteChanges): string {
  const parts: string[] = [];
  const add = (n: number, one: string, many: string): void => {
    if (n > 0) parts.push(`${n} ${n === 1 ? one : many}`);
  };
  add(c.nonBreakingSpaces, "non-breaking space", "non-breaking spaces");
  add(c.smartQuotes, "smart quote", "smart quotes");
  add(c.dashes, "typographic dash", "typographic dashes");
  add(c.ellipses, "ellipsis", "ellipses");
  add(c.zeroWidth, "invisible character", "invisible characters");
  add(c.tabs, "tab", "tabs");
  add(c.trailingWhitespace, "line with trailing spaces", "lines with trailing spaces");
  return parts.join(", ");
}
