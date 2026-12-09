/**
 * Restore real values into text that contains sanitizer placeholders.
 *
 * The browser sanitizes everything before it reaches the server or the AI, so
 * AI answers refer to devices as IP_001, HOST_002, … . When the engineer copies
 * a suggested command, these helpers swap the placeholders back to the real
 * values, using the alias map that exists only in the engineer's browser.
 */
import { BUILTIN_ALIAS_PREFIXES } from "./sanitizer.js";

export interface RestoreResult {
  /** Text with every known placeholder replaced by its real value. */
  text: string;
  /** Placeholders that were replaced (each listed once, in order of appearance). */
  replaced: Array<{ alias: string; value: string }>;
  /**
   * Placeholder-looking tokens with no known value: built-in prefixes (IP_004)
   * or prefixes present in the map, but this number isn't. Left unchanged.
   */
  unresolved: string[];
  /** [REDACTED:…] markers: stripped secrets that can never be restored. */
  redacted: string[];
}

// PREFIX_NNN, e.g. IP_001, IP6_012, HOST_003, CUSTOMER_NAME_001.
const PLACEHOLDER = /\b([A-Z][A-Z0-9]*(?:_[A-Z0-9]+)*?)_(\d{3,})\b/g;
const REDACTED = /\[REDACTED(?::[A-Z0-9_]+)?\]/g;

export function restorePlaceholders(text: string, aliases: Record<string, string>): RestoreResult {
  const known = new Set(BUILTIN_ALIAS_PREFIXES);
  for (const alias of Object.keys(aliases)) {
    const m = /^(.+)_\d+$/.exec(alias);
    if (m) known.add(m[1]);
  }
  const replaced = new Map<string, string>();
  const unresolved = new Set<string>();
  const out = text.replace(PLACEHOLDER, (token: string, prefix: string) => {
    const value = Object.prototype.hasOwnProperty.call(aliases, token) ? aliases[token] : undefined;
    if (value !== undefined) {
      replaced.set(token, value);
      return value;
    }
    if (known.has(prefix)) unresolved.add(token);
    return token;
  });
  return {
    text: out,
    replaced: [...replaced].map(([alias, value]) => ({ alias, value })),
    unresolved: [...unresolved],
    redacted: [...new Set(text.match(REDACTED) ?? [])],
  };
}
