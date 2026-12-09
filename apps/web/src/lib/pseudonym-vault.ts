/**
 * Placeholder map for this browser tab ("vault").
 *
 * Every client-side sanitize() call continues one numbering, so the same real
 * value always gets the same placeholder (IP_001 …) in the composer, drawer and
 * across messages, and the map can later restore real values when the
 * engineer copies a command from an AI answer.
 *
 * The map holds REAL values, so it never leaves the browser: it lives in
 * sessionStorage (this tab only, cleared when the tab closes) and is wiped on
 * logout. Nothing here is sent to the API.
 *
 * Restoring is only safe for conversations whose placeholders were all created
 * with this map. A conversation started in another tab or an earlier session
 * numbered its placeholders independently, so IP_001 there may be a different
 * address: such threads are not "covered" and restore is refused for them.
 */

import type { SanitizeResult, SanitizeSeed } from "@deepconsol/shared/sanitizer";

const STORAGE_ITEM = "deepconsol.pseudonyms.v1";

interface VaultState extends SanitizeSeed {
  /** Chat threads created in this tab (all their placeholders come from this map). */
  threads: string[];
}

const empty = (): VaultState => ({ pseudonymMap: {}, aliases: {}, threads: [] });

function load(): VaultState {
  if (typeof window === "undefined") return empty();
  try {
    const raw = sessionStorage.getItem(STORAGE_ITEM);
    if (!raw) return empty();
    const v = JSON.parse(raw) as Partial<VaultState>;
    return { pseudonymMap: v.pseudonymMap ?? {}, aliases: v.aliases ?? {}, threads: v.threads ?? [] };
  } catch {
    return empty();
  }
}

function save(v: VaultState): void {
  if (typeof window === "undefined") return;
  try { sessionStorage.setItem(STORAGE_ITEM, JSON.stringify(v)); } catch { /* storage full/blocked: keep working unseeded */ }
}

/** Seed for the next sanitize() call. */
export function vaultSeed(): SanitizeSeed {
  const v = load();
  return { pseudonymMap: v.pseudonymMap, aliases: v.aliases };
}

/** Store the (seed-including) maps returned by a seeded sanitize() call. */
export function vaultRecord(result: SanitizeResult): void {
  if (result.pseudonymizations === 0) return;
  const v = load();
  save({ ...v, pseudonymMap: result.pseudonymMap, aliases: result.aliases });
}

/** alias → real value, for restoring copied text. */
export function vaultAliases(): Record<string, string> {
  return load().aliases;
}

export function vaultAddThread(threadId: string): void {
  const v = load();
  if (!v.threads.includes(threadId)) save({ ...v, threads: [...v.threads, threadId] });
}

export function vaultCoversThread(threadId: string | null): boolean {
  return !!threadId && load().threads.includes(threadId);
}

export function vaultClear(): void {
  if (typeof window === "undefined") return;
  try { sessionStorage.removeItem(STORAGE_ITEM); } catch { /* noop */ }
}
