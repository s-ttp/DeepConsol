/**
 * Lets other parts of the workspace read what a terminal session is showing
 * (e.g. the chat, to tell the AI which CLI the engineer is on) without
 * threading xterm instances through React props. Browser-only, in memory.
 */

type ScreenReader = () => string;

const readers = new Map<string, ScreenReader>();

export function registerTerminal(sessionId: string, read: ScreenReader): () => void {
  readers.set(sessionId, read);
  return () => {
    if (readers.get(sessionId) === read) readers.delete(sessionId);
  };
}

/** Plain text of the session's last screenful(s), or null if not open. */
export function readTerminalScreen(sessionId: string | null): string | null {
  if (!sessionId) return null;
  const read = readers.get(sessionId);
  return read ? read() : null;
}
