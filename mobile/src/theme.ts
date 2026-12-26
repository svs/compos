import { Platform, type TextStyle } from "react-native";
import type { FacesMap } from "./types";

export const FONTS = {
  serif: Platform.select({ ios: "Georgia", android: "serif", default: "Georgia, serif" })!,
  mono: Platform.select({
    ios: "Menlo",
    android: "monospace",
    default: "ui-monospace, Menlo, monospace",
  })!,
  sans: Platform.select({
    ios: "System",
    android: "sans-serif",
    default: "-apple-system, BlinkMacSystemFont, sans-serif",
  })!,
};

export interface AppTheme {
  bg: string;
  surface: string;
  panelDim: string;
  surfaceAlt: string;
  fg: string;
  inkSoft: string;
  dim: string;
  border: string;
  ruleSoft: string;
  accent: string;
  accentBg: string;
  warn: string;
  warnBg: string;
  good: string;
  goodBg: string;
  bad: string;
  badBg: string;
  sand: string;
  info: string;
  hlBg: string;
  isDark: boolean;
}

function isColor(v?: string): v is string {
  return !!v && (v.startsWith("#") || v.startsWith("rgb") || v.startsWith("hsl"));
}

function hexLuminance(hex: string): number {
  const clean = hex.replace("#", "");
  const full = clean.length === 3
    ? clean.split("").map((c) => c + c).join("")
    : clean.slice(0, 6);
  if (full.length !== 6) return 0.9;
  const r = parseInt(full.slice(0, 2), 16) / 255;
  const g = parseInt(full.slice(2, 4), 16) / 255;
  const b = parseInt(full.slice(4, 6), 16) / 255;
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

export function resolveTheme(faces: FacesMap): AppTheme {
  const def = faces.default || {};
  const bg = isColor(def.bg) ? def.bg : "#efece2";
  const fg = isColor(def.fg) ? def.fg : "#17160f";
  const isDark = bg.startsWith("#") ? hexLuminance(bg) < 0.4 : false;

  const surface = isColor(faces["window-inactive"]?.bg)
    ? faces["window-inactive"].bg
    : isColor(faces.modeline?.bg)
      ? faces.modeline.bg
      : isDark ? "#1d1b18" : "#f4f1e7";

  const panelDim = isColor(faces.modeline?.bg)
    ? faces.modeline.bg
    : isDark ? "#25231f" : "#eae6d9";

  const inkSoft = isColor(faces.window?.fg)
    ? faces.window.fg
    : isDark ? "#d4cfc3" : "#403d31";

  const dim = isColor(faces.dim?.fg)
    ? faces.dim.fg
    : isColor(faces.shadow?.fg)
      ? faces.shadow.fg
      : isDark ? "#9a958c" : "#7d7a6c";

  const accent = isColor(faces.accent?.fg)
    ? faces.accent.fg
    : isColor(faces.link?.fg)
      ? faces.link.fg
      : isDark ? "#7eb6ff" : "#2c4a91";

  const warn = isColor(faces.warn?.fg)
    ? faces.warn.fg
    : isColor(faces.warning?.fg)
      ? faces.warning.fg
      : isDark ? "#e5b567" : "#8a5a1e";

  const good = isColor(faces.ok?.fg)
    ? faces.ok.fg
    : isColor(faces.good?.fg)
      ? faces.good.fg
      : isDark ? "#6cc070" : "#2e6b45";

  const bad = isColor(faces.alert?.fg)
    ? faces.alert.fg
    : isColor(faces.bad?.fg)
      ? faces.bad.fg
      : isColor(faces.error?.fg)
        ? faces.error.fg
        : isDark ? "#f2777a" : "#a83a2b";

  const sand = isColor(faces.region?.bg)
    ? faces.region.bg
    : isDark ? "#332c1f" : "#e8d5ac";

  const hlBg = isColor(faces["hl-line"]?.bg)
    ? faces["hl-line"].bg
    : panelDim;

  const border = isColor(faces.border?.bg)
    ? faces.border.bg
    : isColor(faces.border?.fg)
      ? faces.border.fg
      : isDark ? "#35322d" : "#cfcabb";

  const ruleSoft = isDark ? "#2c2924" : "#ddd8c9";

  return {
    bg,
    surface,
    panelDim,
    surfaceAlt: panelDim,
    fg,
    inkSoft,
    dim,
    border,
    ruleSoft,
    accent,
    accentBg: isDark ? "rgba(126,182,255,0.14)" : "rgba(44,74,145,0.08)",
    warn,
    warnBg: isDark ? "rgba(229,181,103,0.16)" : "rgba(138,90,30,0.11)",
    good,
    goodBg: isDark ? "rgba(108,192,112,0.16)" : "rgba(46,107,69,0.10)",
    bad,
    badBg: isDark ? "rgba(242,119,122,0.16)" : "rgba(168,58,43,0.10)",
    sand,
    info: accent,
    hlBg,
    isDark,
  };
}

export function styleForClass(cls: string | undefined, faces: FacesMap, theme: AppTheme): TextStyle {
  if (!cls) return { color: theme.fg };
  let color: string = theme.fg;
  let backgroundColor: string | undefined;
  let fontWeight: TextStyle["fontWeight"];
  let fontStyle: TextStyle["fontStyle"];
  const parts = cls.split(/\s+/);

  for (const raw of parts) {
    if (!raw) continue;
    const faceName = raw.startsWith("f-") ? raw.slice(2) : raw;
    const f = faces[faceName];
    if (f) {
      if (isColor(f.fg)) color = f.fg;
      if (isColor(f.bg)) backgroundColor = f.bg;
      if (f.weight === "bold" || f.weight === "600" || f.weight === "700") fontWeight = "600";
      if (f.style === "italic") fontStyle = "italic";
    }

    if (raw === "dim" || raw === "c-dim" || raw === "f-dim") color = theme.dim;
    else if (raw === "warn" || raw === "f-warn" || raw === "sa-stars" || raw === "sa-stars-cell") color = theme.warn;
    else if (raw === "good" || raw === "f-good") color = theme.good;
    else if (raw === "bad" || raw === "f-bad" || raw === "error" || raw === "f-error") color = theme.bad;
    else if (raw === "info" || raw === "f-info" || raw === "accent" || raw === "f-accent") color = theme.accent;
    else if (raw === "sa-name-cell" || raw === "bold" || raw === "c-action-key") fontWeight = "600";
  }

  return { color, backgroundColor, fontWeight, fontStyle };
}
