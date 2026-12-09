"use client";

import { useEffect, useImperativeHandle, useLayoutEffect, useRef, useState, forwardRef } from "react";
import { Terminal as XTerm } from "@xterm/xterm";
import { FitAddon } from "@xterm/addon-fit";
import { SearchAddon } from "@xterm/addon-search";
import { WebLinksAddon } from "@xterm/addon-web-links";
import { Unicode11Addon } from "@xterm/addon-unicode11";
import { WebglAddon } from "@xterm/addon-webgl";
import { useSettings } from "./SettingsContext";
import { normalizePaste, describePasteChanges, type NormalizedPaste } from "@deepconsol/shared/paste";
import { isCliError, isIdlePrompt } from "@deepconsol/shared/device";
import { registerTerminal } from "@/lib/terminal-registry";

/** How long to wait for the device prompt after each pasted line before pausing. */
const LINE_PROMPT_TIMEOUT_MS = 20_000;
/** Output must be quiet this long before a prompt counts as "ready". */
const OUTPUT_QUIET_MS = 350;

interface RunState {
  index: number;
  total: number;
  line: string;
  /** "waiting" while the line runs; "paused" when it needs the engineer. */
  status: "waiting" | "paused";
  message?: string;
}

interface PasteApi {
  pasteAll: (p: NormalizedPaste) => void;
  runLines: (p: NormalizedPaste) => void;
  stop: () => void;
  resume: (decision: "continue" | "stop") => void;
}

export interface TerminalHandle {
  search: (q: string) => void;
  focus: () => void;
  getSelection: () => string;
  fit: () => void;
}

export interface TerminalProps {
  sessionId: string;
  onSelectionChange: (selection: string) => void;
  onContextMenu: (selection: string, x: number, y: number) => void;
  onClose: () => void;
}

const Terminal = forwardRef<TerminalHandle, TerminalProps>(function Terminal(
  { sessionId, onSelectionChange, onContextMenu, onClose },
  ref
) {
  const containerRef = useRef<HTMLDivElement | null>(null);
  const xtermRef = useRef<XTerm | null>(null);
  const fitRef = useRef<FitAddon | null>(null);
  const searchRef = useRef<SearchAddon | null>(null);
  const wsRef = useRef<WebSocket | null>(null);
  const pasteApiRef = useRef<PasteApi | null>(null);
  const [pasteRequest, setPasteRequest] = useState<NormalizedPaste | null>(null);
  const [runState, setRunState] = useState<RunState | null>(null);
  const [notice, setNotice] = useState<string | null>(null);

  const { settings } = useSettings();

  // Keep the latest callbacks in refs so the WS-attach effect can fire ONCE
  // per session. Otherwise every parent re-render produces new prop function
  // identities, retriggers the effect, and closes the live SSH session.
  const onSelectionChangeRef = useRef(onSelectionChange);
  const onContextMenuRef = useRef(onContextMenu);
  const onCloseRef = useRef(onClose);
  useLayoutEffect(() => { onSelectionChangeRef.current = onSelectionChange; });
  useLayoutEffect(() => { onContextMenuRef.current = onContextMenu; });
  useLayoutEffect(() => { onCloseRef.current = onClose; });

  useEffect(() => {
    if (!containerRef.current) return;

    const getTheme = () => {
      const base = {
        background: "#000000",
        foreground: "#e2e8f0",
        cursor: "#38bdf8",
        // Brand-purple translucent — reads against any ANSI color the shell
        // emits, and ties the terminal to the rest of the workspace palette.
        selectionBackground: "rgba(138, 43, 226, 0.4)",
        black: "#000000",
        red: "#f87171",
        green: "#4ade80",
        yellow: "#facc15",
        blue: "#60a5fa",
        magenta: "#c084fc",
        cyan: "#22d3ee",
        white: "#e2e8f0",
      };
      if (settings.terminalTheme === "mac-green") {
        return {
          ...base,
          foreground: "#00FF00",
          cursor: "#00FF00",
          selectionBackground: "#004400",
          green: "#00FF00",
        };
      }
      return base;
    };

    const term = new XTerm({
      cursorBlink: true,
      fontFamily: settings.terminalFontFamily,
      fontSize: settings.terminalFontSize,
      scrollback: 10000,
      allowProposedApi: true,
      theme: getTheme(),
    });
    const fit = new FitAddon();
    const search = new SearchAddon();
    term.loadAddon(fit);
    term.loadAddon(search);
    term.loadAddon(new WebLinksAddon());
    term.loadAddon(new Unicode11Addon());
    term.unicode.activeVersion = "11";
    try {
      const webgl = new WebglAddon();
      term.loadAddon(webgl);
    } catch {
      /* WebGL unavailable; canvas renderer used as fallback. */
    }

    term.open(containerRef.current);
    fit.fit();

    xtermRef.current = term;
    fitRef.current = fit;
    searchRef.current = search;

    // WSS connect — uses the public host from the browser's location, so works
    // both for self-signed deploys at https://<public-ip>/ and via reverse-proxy.
    const wsScheme = window.location.protocol === "https:" ? "wss" : "ws";
    const url = `${wsScheme}://${window.location.host}/terminal/connect/${sessionId}`;
    const ws = new WebSocket(url);
    wsRef.current = ws;

    ws.onopen = () => {
      const { rows, cols } = term;
      ws.send(JSON.stringify({ type: "resize", rows, cols }));
    };
    // Output activity, used to tell when a pasted line has finished running.
    let lastOutputAt = 0;
    let outputSeq = 0;

    ws.onmessage = (ev) => {
      try {
        const frame = JSON.parse(ev.data);
        if (frame.type === "data") {
          lastOutputAt = Date.now();
          outputSeq += 1;
          term.write(frame.data);
        } else if (frame.type === "ready") {
          term.writeln("\x1b[2;37m[deepconsol] connected\x1b[0m");
        } else if (frame.type === "error") {
          term.writeln(`\r\n\x1b[31m[deepconsol] ${frame.message}\x1b[0m`);
        }
      } catch {
        /* ignore parse errors */
      }
    };
    ws.onclose = () => {
      term.writeln("\r\n\x1b[2;37m[deepconsol] disconnected\x1b[0m");
      onCloseRef.current();
    };

    const sendInput = (d: string): void => {
      if (ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify({ type: "input", data: d }));
    };
    const onData = term.onData(sendInput);

    // ── Screen access ────────────────────────────────────────────────────
    const lineAt = (y: number): string => term.buffer.active.getLine(y)?.translateToString(true) ?? "";
    const cursorRow = (): number => term.buffer.active.baseY + term.buffer.active.cursorY;
    const readScreen = (maxRows = 150): string => {
      const buf = term.buffer.active;
      const end = cursorRow();
      const out: string[] = [];
      for (let y = Math.max(0, end - maxRows); y <= end; y++) {
        const line = buf.getLine(y);
        if (!line) continue;
        const text = line.translateToString(true);
        if (line.isWrapped && out.length > 0) out[out.length - 1] += text;
        else out.push(text);
      }
      return out.join("\n");
    };
    const unregisterScreen = registerTerminal(sessionId, () => readScreen());

    // ── Paste ────────────────────────────────────────────────────────────
    // Text pasted into a device CLI is cleaned (non-breaking spaces, smart
    // quotes, tabs that would trigger completion, …). Multi-line pastes ask
    // first: sending everything at once lets a failing line run straight into
    // the next one (e.g. Junos dropping the spaces of every following word).
    const sleep = (ms: number): Promise<void> => new Promise((r) => setTimeout(r, ms));
    type PasteRun = { cancelled: boolean; resume?: (d: "continue" | "stop") => void };
    let run = null as PasteRun | null;

    const pasteAll = (p: NormalizedPaste): void => {
      let data = p.lines.join("\r") + (p.endsWithNewline ? "\r" : "");
      if (term.modes.bracketedPasteMode) data = `\x1b[200~${data}\x1b[201~`;
      sendInput(data);
      term.focus();
    };

    const waitForPrompt = async (
      r: PasteRun,
      promptText: string,
      seqBefore: number
    ): Promise<"ready" | "timeout" | "cancelled"> => {
      const deadline = Date.now() + LINE_PROMPT_TIMEOUT_MS;
      while (Date.now() < deadline) {
        await sleep(150);
        if (r.cancelled) return "cancelled";
        if (outputSeq === seqBefore || Date.now() - lastOutputAt < OUTPUT_QUIET_MS) continue;
        const cur = lineAt(cursorRow()).trimEnd();
        if ((promptText !== "" && cur === promptText) || isIdlePrompt(cur)) return "ready";
      }
      return "timeout";
    };

    const firstError = (fromRow: number): string | null => {
      for (let y = fromRow + 1; y < cursorRow(); y++) {
        const l = lineAt(y);
        if (isCliError(l)) return l.trim();
      }
      return null;
    };

    const pauseFor = (r: PasteRun, state: RunState): Promise<"continue" | "stop"> =>
      new Promise((resolve) => {
        r.resume = (d) => { r.resume = undefined; resolve(d); };
        setRunState(state);
      });

    const runLines = async (p: NormalizedPaste): Promise<void> => {
      if (run) return;
      const r: PasteRun = { cancelled: false };
      run = r;
      term.focus();
      const promptText = lineAt(cursorRow()).trimEnd();
      const total = p.lines.length;
      try {
        for (let i = 0; i < total; i++) {
          if (r.cancelled) break;
          const line = p.lines[i];
          const last = i === total - 1;
          const submit = !last || p.endsWithNewline;
          setRunState({ index: i, total, line, status: "waiting" });
          const startRow = cursorRow();
          const seqBefore = outputSeq;
          sendInput(line + (submit ? "\r" : ""));
          if (!submit) break; // last line typed, left for the engineer to review and press Enter
          const res = await waitForPrompt(r, promptText, seqBefore);
          if (res === "cancelled") break;
          const err = res === "ready" ? firstError(startRow) : null;
          if (res === "timeout" || err) {
            const message =
              res === "timeout"
                ? `No prompt after ${LINE_PROMPT_TIMEOUT_MS / 1000} s. The device may be paging (---(more)---) or still running. Answer it in the terminal, then continue.`
                : `The device reported an error: ${err}`;
            if (last) {
              setNotice(`Line ${i + 1} of ${total}: ${message}`);
              break;
            }
            const d = await pauseFor(r, { index: i, total, line, status: "paused", message });
            if (d === "stop" || r.cancelled) break;
          }
        }
      } finally {
        if (run === r) run = null;
        setRunState(null);
        term.focus();
      }
    };

    pasteApiRef.current = {
      pasteAll,
      runLines: (p) => { void runLines(p); },
      stop: () => { if (run) { run.cancelled = true; run.resume?.("stop"); } },
      resume: (d) => run?.resume?.(d),
    };

    const handlePaste = (ev: ClipboardEvent): void => {
      const text = ev.clipboardData?.getData("text/plain");
      if (!text) return;
      // Capture phase on the container: runs before xterm's own paste handler.
      ev.preventDefault();
      ev.stopPropagation();
      const p = normalizePaste(text);
      if (p.lines.length === 0) return;
      if (run) {
        setNotice("A paste is still being sent. Stop it first.");
        return;
      }
      if (p.lines.length === 1) {
        pasteAll(p);
        if (p.changeCount > 0) setNotice(`Pasted with fixes: ${describePasteChanges(p.changes)}.`);
        return;
      }
      setPasteRequest(p);
    };

    const onResize = (): void => {
      try { fit.fit(); } catch { /* noop */ }
      const { rows, cols } = term;
      if (ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify({ type: "resize", rows, cols }));
    };
    const ro = new ResizeObserver(onResize);
    ro.observe(containerRef.current);
    window.addEventListener("resize", onResize);

    const onSelection = term.onSelectionChange(() => {
      onSelectionChangeRef.current(term.getSelection());
    });

    const containerEl = containerRef.current;
    const handleContextMenu = (ev: MouseEvent): void => {
      const sel = term.getSelection();
      if (!sel) return;
      ev.preventDefault();
      onContextMenuRef.current(sel, ev.clientX, ev.clientY);
    };
    containerEl.addEventListener("contextmenu", handleContextMenu);
    containerEl.addEventListener("paste", handlePaste, true);

    return () => {
      onData.dispose();
      onSelection.dispose();
      ro.disconnect();
      window.removeEventListener("resize", onResize);
      containerEl.removeEventListener("contextmenu", handleContextMenu);
      containerEl.removeEventListener("paste", handlePaste, true);
      if (run) { run.cancelled = true; run.resume?.("stop"); }
      pasteApiRef.current = null;
      unregisterScreen();
      try { ws.close(); } catch { /* noop */ }
      term.dispose();
      xtermRef.current = null;
    };
    // Only `sessionId` should re-trigger this effect; handlers are accessed
    // via refs above to avoid closing the SSH session on parent re-renders.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [sessionId]);

  // Update xterm options when settings change
  useEffect(() => {
    if (!xtermRef.current) return;
    
    xtermRef.current.options.fontFamily = settings.terminalFontFamily;
    xtermRef.current.options.fontSize = settings.terminalFontSize;
    
    const baseTheme = {
      background: "#000000",
      foreground: "#e2e8f0",
      cursor: "#38bdf8",
      selectionBackground: "#334155",
      black: "#000000",
      red: "#f87171",
      green: "#4ade80",
      yellow: "#facc15",
      blue: "#60a5fa",
      magenta: "#c084fc",
      cyan: "#22d3ee",
      white: "#e2e8f0",
    };
    if (settings.terminalTheme === "mac-green") {
      xtermRef.current.options.theme = {
        ...baseTheme,
        foreground: "#00FF00",
        cursor: "#00FF00",
        selectionBackground: "#004400",
        green: "#00FF00",
      };
    } else {
      xtermRef.current.options.theme = baseTheme;
    }
    
    // Changing font size requires refitting
    setTimeout(() => {
      try { fitRef.current?.fit(); } catch { /* noop */ }
    }, 10);
  }, [settings.terminalFontFamily, settings.terminalFontSize, settings.terminalTheme]);

  useImperativeHandle(ref, () => ({
    search: (q: string) => searchRef.current?.findNext(q),
    focus: () => xtermRef.current?.focus(),
    getSelection: () => xtermRef.current?.getSelection() ?? "",
    fit: () => fitRef.current?.fit(),
  }));

  // Notices fade on their own.
  useEffect(() => {
    if (!notice) return;
    const t = setTimeout(() => setNotice(null), 6000);
    return () => clearTimeout(t);
  }, [notice]);

  return (
    <div className="relative h-full w-full">
      <div ref={containerRef} className="xterm-container h-full w-full" />
      {pasteRequest && (
        <PasteDialog
          paste={pasteRequest}
          onLineByLine={() => { const p = pasteRequest; setPasteRequest(null); pasteApiRef.current?.runLines(p); }}
          onAllAtOnce={() => { const p = pasteRequest; setPasteRequest(null); pasteApiRef.current?.pasteAll(p); }}
          onCancel={() => { setPasteRequest(null); xtermRef.current?.focus(); }}
        />
      )}
      {runState && (
        <div className="absolute inset-x-3 bottom-3 z-20 rounded-md border border-white/10 bg-ink-900/95 px-3 py-2 text-xs text-ink-100 shadow-lg backdrop-blur">
          <div className="flex items-center gap-3">
            <span className="shrink-0 text-ink-400">
              Line {runState.index + 1} of {runState.total}
            </span>
            <code className="min-w-0 flex-1 truncate font-mono text-ink-100">{runState.line}</code>
            {runState.status === "waiting" && <span className="shrink-0 text-ink-400">waiting for the prompt…</span>}
            {runState.status === "paused" && (
              <button
                onClick={() => pasteApiRef.current?.resume("continue")}
                className="shrink-0 rounded border border-brand-green/40 px-2 py-0.5 text-brand-green hover:bg-brand-green/10"
              >
                Send next line
              </button>
            )}
            <button
              onClick={() => pasteApiRef.current?.stop()}
              className="shrink-0 rounded border border-white/15 px-2 py-0.5 text-ink-200 hover:bg-white/10"
            >
              Stop
            </button>
          </div>
          {runState.message && <div className="mt-1 text-amber-400">{runState.message}</div>}
        </div>
      )}
      {notice && !runState && (
        <div className="absolute inset-x-3 bottom-3 z-20 rounded-md border border-amber-500/40 bg-ink-900/95 px-3 py-2 text-xs text-amber-300 shadow-lg">
          {notice}
        </div>
      )}
    </div>
  );
});

function PasteDialog({
  paste,
  onLineByLine,
  onAllAtOnce,
  onCancel,
}: {
  paste: NormalizedPaste;
  onLineByLine: () => void;
  onAllAtOnce: () => void;
  onCancel: () => void;
}) {
  const shown = paste.lines.slice(0, 12);
  const fixes = describePasteChanges(paste.changes);
  return (
    <div
      className="absolute inset-0 z-30 grid place-items-center bg-black/60 p-4"
      onKeyDown={(e) => { if (e.key === "Escape") onCancel(); }}
    >
      <div className="w-full max-w-lg rounded-lg border border-ink-800 bg-ink-900 p-4 text-sm text-ink-100 shadow-xl">
        <div className="mb-2 font-semibold">Paste {paste.lines.length} lines into the device?</div>
        <pre className="mb-3 max-h-48 overflow-auto rounded border border-ink-800 bg-black p-2 font-mono text-xs leading-snug">
          {shown.map((l, i) => `${String(i + 1).padStart(2, " ")}  ${l}`).join("\n")}
          {paste.lines.length > shown.length ? `\n    … ${paste.lines.length - shown.length} more` : ""}
        </pre>
        <ul className="mb-3 space-y-1 text-xs text-ink-300">
          <li>
            <span className="text-ink-100">Line by line</span> waits for the device prompt after each line and
            stops if the device reports an error.
          </li>
          {!paste.endsWithNewline && <li>The last line is typed without pressing Enter, so you can check it first.</li>}
          {fixes && <li className="text-amber-300">Cleaned for the CLI: {fixes}.</li>}
        </ul>
        <div className="flex justify-end gap-2">
          <button onClick={onCancel} className="rounded border border-white/15 px-3 py-1.5 text-xs hover:bg-white/10">
            Cancel
          </button>
          <button onClick={onAllAtOnce} className="rounded border border-white/15 px-3 py-1.5 text-xs hover:bg-white/10">
            Paste all at once
          </button>
          <button
            autoFocus
            onClick={onLineByLine}
            className="rounded bg-brand-purple px-3 py-1.5 text-xs font-medium text-white hover:opacity-90"
          >
            Send line by line
          </button>
        </div>
      </div>
    </div>
  );
}

export default Terminal;
