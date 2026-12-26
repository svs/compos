import { useCallback, useEffect, useRef, useState } from "react";
import { AppState, Linking } from "react-native";
import AsyncStorage from "@react-native-async-storage/async-storage";
import type {
  ConnectionStatus,
  FacesMap,
  ServerState,
  SheetKind,
  SheetResponse,
  SheetSection,
} from "./types";

const URL_KEY = "compos-mobile-server-url";
const URLS_KEY = "compos-mobile-server-urls";
const TOKEN_KEY = "compos-mobile-token";
const FRAME_KEY = "compos-mobile-frame-id";

export function normalizeBaseUrl(raw: string): string {
  const trimmed = raw.trim();
  if (!trimmed) return "";
  const withScheme = /^https?:\/\//i.test(trimmed) ? trimmed : `http://${trimmed}`;
  return withScheme.replace(/\/m(?:\/.*)?$/, "").replace(/\/+$/, "");
}

export function toWebSocketUrl(baseUrl: string, token?: string): string {
  const norm = normalizeBaseUrl(baseUrl);
  if (!norm) return "";
  const ws = norm.replace(/^https:\/\//i, "wss://").replace(/^http:\/\//i, "ws://");
  const q = token ? `?token=${encodeURIComponent(token)}` : "";
  return `${ws}/client${q}`;
}

export function resolveMediaUrl(baseUrl: string, src?: string, token?: string): string | null {
  if (!src) return null;
  if (/^https?:\/\//i.test(src) || src.startsWith("data:")) return src;
  const norm = normalizeBaseUrl(baseUrl);
  if (!norm) return null;
  const full = src.startsWith("/") ? `${norm}${src}` : `${norm}/${src}`;
  if (!token) return full;
  const sep = full.includes("?") ? "&" : "?";
  return `${full}${sep}token=${encodeURIComponent(token)}`;
}

export function parsePairUri(raw: string): { urls: string[]; token: string } | null {
  const s = raw.trim();
  if (!s.startsWith("compos://pair?")) return null;
  const query = s.slice("compos://pair?".length);
  const urls: string[] = [];
  let token = "";
  for (const part of query.split("&")) {
    const eq = part.indexOf("=");
    if (eq < 0) continue;
    const k = decodeURIComponent(part.slice(0, eq));
    const v = decodeURIComponent(part.slice(eq + 1).replace(/\+/g, " "));
    if (k === "u" && v) urls.push(normalizeBaseUrl(v));
    else if (k === "t" && v) token = v;
  }
  return urls.length > 0 ? { urls, token } : null;
}

function firstReachable(urls: string[], token: string): Promise<string | null> {
  if (urls.length === 0) return Promise.resolve(null);
  return new Promise((resolve) => {
    let settled = false;
    let remaining = urls.length;
    const sockets: WebSocket[] = [];
    const finish = (winner: string | null) => {
      if (settled) return;
      settled = true;
      for (const s of sockets) {
        try { s.close(); } catch (_) {}
      }
      resolve(winner);
    };
    for (const baseUrl of urls) {
      const wsUrl = toWebSocketUrl(baseUrl, token);
      console.log("[compos] probing ->", baseUrl);
      const ws = new WebSocket(wsUrl);
      sockets.push(ws);
      const timer = setTimeout(() => {
        try { ws.close(); } catch (_) {}
        if (--remaining === 0) finish(null);
      }, 3500);
      ws.onopen = () => {
        clearTimeout(timer);
        console.log("[compos] reachable ->", baseUrl);
        finish(baseUrl);
      };
      ws.onerror = () => {
        clearTimeout(timer);
        if (--remaining === 0) finish(null);
      };
    }
  });
}

export function useComposClient() {
  const [serverUrl, setServerUrlState] = useState<string>("");
  const [token, setTokenState] = useState<string>("");
  const [urlLoaded, setUrlLoaded] = useState(false);
  const [status, setStatus] = useState<ConnectionStatus>("disconnected");
  const [error, setError] = useState<string | null>(null);
  const [state, setState] = useState<ServerState | null>(null);
  const [faces, setFaces] = useState<FacesMap>({});
  const [sheet, setSheet] = useState<SheetKind | null>(null);
  const [sheetFilter, setSheetFilter] = useState<string>("");
  const [sheetSections, setSheetSections] = useState<SheetSection[]>([]);
  const [sheetLoading, setSheetLoading] = useState(false);

  const wsRef = useRef<WebSocket | null>(null);
  const frameRef = useRef<string | null>(null);
  const triesRef = useRef(0);
  const reconnectTimer = useRef<ReturnType<typeof setTimeout> | null>(null);
  const pingTimer = useRef<ReturnType<typeof setInterval> | null>(null);
  const urlRef = useRef<string>("");
  const urlsRef = useRef<string[]>([]);
  const tokenRef = useRef<string>("");
  const historyRef = useRef<string[]>([]);
  const seqRef = useRef(0);
  const ackWaiters = useRef<Map<string, (ok: boolean) => void>>(new Map());
  const sheetRef = useRef<SheetKind | null>(null);
  const sheetFilterRef = useRef<string>("");

  sheetRef.current = sheet;
  sheetFilterRef.current = sheetFilter;

  useEffect(() => {
    (async () => {
      const [savedUrl, savedUrls, savedToken, savedFrame] = await Promise.all([
        AsyncStorage.getItem(URL_KEY),
        AsyncStorage.getItem(URLS_KEY),
        AsyncStorage.getItem(TOKEN_KEY),
        AsyncStorage.getItem(FRAME_KEY),
      ]);
      if (savedFrame) frameRef.current = savedFrame;
      if (savedUrls) {
        try {
          const parsed = JSON.parse(savedUrls);
          if (Array.isArray(parsed)) urlsRef.current = parsed;
        } catch (_) {}
      }
      if (savedToken) {
        tokenRef.current = savedToken;
        setTokenState(savedToken);
      }
      if (savedUrl) {
        urlRef.current = savedUrl;
        setServerUrlState(savedUrl);
      }
      setUrlLoaded(true);
    })();
  }, []);

  const clearTimers = () => {
    if (reconnectTimer.current) {
      clearTimeout(reconnectTimer.current);
      reconnectTimer.current = null;
    }
    if (pingTimer.current) {
      clearInterval(pingTimer.current);
      pingTimer.current = null;
    }
  };

  const sendRaw = useCallback((payload: Record<string, unknown>): boolean => {
    const ws = wsRef.current;
    if (!ws || ws.readyState !== WebSocket.OPEN) return false;
    ws.send(JSON.stringify(payload));
    return true;
  }, []);

  const sendWithAck = useCallback((payload: Record<string, unknown>): Promise<boolean> => {
    const id = `r${++seqRef.current}`;
    const ok = sendRaw({ ...payload, id });
    if (!ok) return Promise.resolve(false);
    return new Promise((resolve) => {
      const t = setTimeout(() => {
        ackWaiters.current.delete(id);
        resolve(false);
      }, 15000);
      ackWaiters.current.set(id, (res) => {
        clearTimeout(t);
        resolve(res);
      });
    });
  }, [sendRaw]);

  const connect = useCallback((targetUrl?: string, targetToken?: string) => {
    const base = normalizeBaseUrl(targetUrl ?? urlRef.current);
    const tok = targetToken ?? tokenRef.current;
    const wsUrl = toWebSocketUrl(base, tok);
    if (!wsUrl) {
      setStatus("disconnected");
      return;
    }

    clearTimers();
    if (wsRef.current) {
      try { wsRef.current.close(); } catch (_) {}
      wsRef.current = null;
    }

    console.log("[compos] connecting ->", wsUrl);
    setError(null);
    setStatus(triesRef.current > 0 ? "reconnecting" : "connecting");

    const ws = new WebSocket(wsUrl);
    wsRef.current = ws;
    const openTimeout = setTimeout(() => {
      if (wsRef.current === ws && ws.readyState === WebSocket.CONNECTING) {
        setError(`Timed out reaching ${wsUrl} (check Tailscale is on)`);
        try { ws.close(); } catch (_) {}
      }
    }, 8000);

    ws.onopen = () => {
      clearTimeout(openTimeout);
      console.log("[compos] open ->", wsUrl);
      triesRef.current = 0;
      setStatus("connected");
      setError(null);
      ws.send(JSON.stringify({
        type: "hello",
        frame: frameRef.current,
        rows: 40,
      }));
      pingTimer.current = setInterval(() => {
        if (ws.readyState === WebSocket.OPEN) {
          ws.send(JSON.stringify({ type: "ping" }));
        }
      }, 25000);
    };

    ws.onmessage = (ev) => {
      try {
        const msg = JSON.parse(String(ev.data));
        if (msg.type === "state") {
          const st = msg as ServerState;
          if (st.frame && st.frame !== frameRef.current) {
            frameRef.current = st.frame;
            AsyncStorage.setItem(FRAME_KEY, st.frame).catch(() => {});
          }
          if (st.faces) setFaces(st.faces);
          const buf = st.header?.buffer;
          if (buf) {
            const h = historyRef.current;
            if (h[h.length - 1] !== buf) {
              h.push(buf);
              if (h.length > 30) h.shift();
            }
          }
          setState(st);
        } else if (msg.type === "sheet") {
          const sr = msg as SheetResponse;
          if (sr.sheet === sheetRef.current) {
            setSheetSections(sr.sections || []);
            setSheetLoading(false);
          }
        } else if (msg.type === "ack" && msg.id) {
          const cb = ackWaiters.current.get(msg.id);
          if (cb) {
            ackWaiters.current.delete(msg.id);
            cb(!!msg.ok);
          }
        } else if (msg.type === "navigate" && typeof msg.url === "string") {
          Linking.openURL(msg.url).catch(() => {});
        } else if (msg.type === "error" && typeof msg.message === "string") {
          setError(msg.message);
        }
      } catch (_) {}
    };

    ws.onerror = (ev: any) => {
      console.log("[compos] error ->", wsUrl, ev?.message || "unreachable");
      const detail = ev?.message ? `: ${ev.message}` : "";
      setError(`Could not reach ${wsUrl}${detail}`);
    };

    ws.onclose = (ev: any) => {
      clearTimeout(openTimeout);
      console.log("[compos] close ->", wsUrl, ev?.code, ev?.reason);
      if (ev?.code && ev.code !== 1000) {
        setError(`Closed (${ev.code}) on ${wsUrl}`);
      }
      clearTimers();
      if (wsRef.current !== ws) return;
      wsRef.current = null;
      const attempt = ++triesRef.current;
      const delay = [300, 600, 1200, 2500, 5000][Math.min(attempt - 1, 4)];
      const candidates = urlsRef.current.length > 1 ? urlsRef.current : [base];
      const nextBase = candidates[attempt % candidates.length];
      setStatus("reconnecting");
      reconnectTimer.current = setTimeout(() => connect(nextBase), delay);
    };
  }, []);

  useEffect(() => {
    if (urlLoaded && serverUrl) {
      connect(serverUrl);
    }
    return () => {
      clearTimers();
      if (wsRef.current) {
        try { wsRef.current.close(); } catch (_) {}
      }
    };
  }, [urlLoaded, serverUrl, connect]);

  useEffect(() => {
    const sub = AppState.addEventListener("change", (next) => {
      if (next === "active" && urlRef.current) {
        const ws = wsRef.current;
        if (!ws || ws.readyState !== WebSocket.OPEN) {
          triesRef.current = 0;
          connect(urlRef.current);
        }
      }
    });
    return () => sub.remove();
  }, [connect]);

  const setServerUrl = useCallback(async (raw: string, nextToken?: string) => {
    const norm = normalizeBaseUrl(raw);
    const tok = nextToken !== undefined ? nextToken : tokenRef.current;
    const same = norm === urlRef.current && tok === tokenRef.current;
    urlRef.current = norm;
    tokenRef.current = tok;
    triesRef.current = 0;
    await Promise.all([
      AsyncStorage.setItem(URL_KEY, norm),
      tok ? AsyncStorage.setItem(TOKEN_KEY, tok) : AsyncStorage.removeItem(TOKEN_KEY),
    ]);
    setTokenState(tok);
    setServerUrlState(norm);
    if (same) connect(norm, tok);
  }, [connect]);

  const pairFromQr = useCallback(async (raw: string): Promise<{ ok: boolean; error?: string }> => {
    console.log("[compos] pairFromQr ->", raw.slice(0, 60));
    const parsed = parsePairUri(raw);
    if (!parsed) {
      setError("Not a compos pairing QR code");
      return { ok: false, error: "Not a compos pairing QR code" };
    }
    setStatus("connecting");
    setError(null);
    urlsRef.current = parsed.urls;
    await AsyncStorage.setItem(URLS_KEY, JSON.stringify(parsed.urls));
    const winner = await firstReachable(parsed.urls, parsed.token);
    if (winner) {
      await setServerUrl(winner, parsed.token);
      return { ok: true };
    }
    const fallback = parsed.urls[parsed.urls.length - 1] || parsed.urls[0];
    await setServerUrl(fallback, parsed.token);
    setError(`Could not reach ${parsed.urls.join(" or ")}`);
    return { ok: false, error: `Could not reach ${parsed.urls.join(" or ")}` };
  }, [setServerUrl]);

  const openSheet = useCallback((kind: SheetKind, filter = "") => {
    setSheet(kind);
    setSheetFilter(filter);
    setSheetLoading(true);
    sendRaw({ type: "sheet_open", sheet: kind, filter });
  }, [sendRaw]);

  const filterSheet = useCallback((filter: string) => {
    setSheetFilter(filter);
    if (sheetRef.current) {
      sendRaw({ type: "sheet_open", sheet: sheetRef.current, filter });
    }
  }, [sendRaw]);

  const closeSheet = useCallback(() => {
    setSheet(null);
    setSheetFilter("");
    setSheetSections([]);
    setSheetLoading(false);
  }, []);

  const pickSheetRow = useCallback((id: string) => {
    if (!sheetRef.current) return;
    sendRaw({ type: "sheet_pick", sheet: sheetRef.current, id });
    closeSheet();
  }, [sendRaw, closeSheet]);

  const closeChat = useCallback((id: string) => {
    sendRaw({ type: "chat_close", id, sheet: sheetRef.current, filter: sheetFilterRef.current });
  }, [sendRaw]);

  const goBack = useCallback(() => {
    if (sheetRef.current) {
      closeSheet();
      return;
    }
    const h = historyRef.current;
    const prev = h.length >= 2 ? h[h.length - 2] : "";
    if (h.length >= 2) h.pop();
    sendRaw({ type: "back", buf: prev });
  }, [closeSheet, sendRaw]);

  return {
    serverUrl,
    token,
    urlLoaded,
    setServerUrl,
    pairFromQr,
    status,
    error,
    reconnect: () => { triesRef.current = 0; connect(); },
    state,
    faces,
    sheet,
    sheetFilter,
    sheetSections,
    sheetLoading,
    openSheet,
    filterSheet,
    closeSheet,
    pickSheetRow,
    closeChat,
    goBack,
    sendBlockClick: (id: string) => sendRaw({ type: "block_click", win: state?.win, id }),
    sendUiCmd: (cmd: string, buf?: string) => sendRaw({ type: "ui_cmd", win: state?.win, cmd, buf }),
    runCommand: (name: string) => sendWithAck({ type: "command", name }),
    sendKey: (k: string) => sendRaw({ type: "key", k }),
    sendKeys: (ks: string[]) => sendRaw({ type: "keys", ks }),
    pickCandidate: (i: number) => sendRaw({ type: "cand", i }),
    pickMbTab: (i: number) => sendRaw({ type: "mb_tab", i }),
    pickTransient: (i: number) => sendRaw({ type: "transient_pick", i }),
    nav: (to: "new" | "new-group" | "llm-configure" | "mx") => {
      closeSheet();
      sendRaw({ type: "nav", to });
    },
    compose: (text: string) => sendWithAck({ type: "compose", text }),
    steer: () => sendWithAck({ type: "steer" }),
    toggleStar: () => sendRaw({ type: "star" }),
    closeDetail: () => sendRaw({ type: "detail_close" }),
    saveDraftText: (buf: string, text: string, saveCmd?: string) =>
      sendWithAck({ type: "buffer_set_text", buf, text, save_cmd: saveCmd }),
  };
}
