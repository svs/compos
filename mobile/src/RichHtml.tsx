import React from "react";
import { Image, Linking, ScrollView, StyleSheet, Text, View } from "react-native";
import { resolveMediaUrl } from "./client";
import { AppTheme, FONTS } from "./theme";

interface RichHtmlProps {
  html: string;
  theme: AppTheme;
  serverUrl: string;
  token?: string;
}

function decodeEntities(s: string): string {
  return s
    .replace(/&amp;/g, "&")
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&quot;/g, "\"")
    .replace(/&#39;/g, "'")
    .replace(/&apos;/g, "'")
    .replace(/&nbsp;/g, " ")
    .replace(/&#(\d+);/g, (_, n) => String.fromCharCode(Number(n)))
    .replace(/&#x([0-9a-fA-F]+);/g, (_, h) => String.fromCharCode(parseInt(h, 16)));
}

function stripTags(s: string): string {
  return decodeEntities(s.replace(/<[^>]+>/g, ""));
}

function renderInline(raw: string, theme: AppTheme, baseKey: string): React.ReactNode[] {
  const nodes: React.ReactNode[] = [];
  const tokenRe = /<(strong|b|em|i|code|a|br)([^>]*)>([\s\S]*?)<\/\1>|<br\s*\/?>/gi;
  let last = 0;
  let m: RegExpExecArray | null;
  let idx = 0;

  while ((m = tokenRe.exec(raw)) !== null) {
    if (m.index > last) {
      const plain = stripTags(raw.slice(last, m.index));
      if (plain) nodes.push(<Text key={`${baseKey}-t${idx++}`}>{plain}</Text>);
    }

    if (m[0].toLowerCase().startsWith("<br")) {
      nodes.push(<Text key={`${baseKey}-br${idx++}`}>{"\n"}</Text>);
    } else {
      const tag = m[1].toLowerCase();
      const attrs = m[2] || "";
      const inner = m[3] || "";
      if (tag === "strong" || tag === "b") {
        nodes.push(
          <Text key={`${baseKey}-b${idx++}`} style={{ fontWeight: "700", color: theme.fg }}>
            {renderInline(inner, theme, `${baseKey}-b${idx}`)}
          </Text>
        );
      } else if (tag === "em" || tag === "i") {
        nodes.push(
          <Text key={`${baseKey}-i${idx++}`} style={{ fontStyle: "italic" }}>
            {renderInline(inner, theme, `${baseKey}-i${idx}`)}
          </Text>
        );
      } else if (tag === "code") {
        nodes.push(
          <Text
            key={`${baseKey}-c${idx++}`}
            style={{
              fontFamily: FONTS.mono,
              fontSize: 12.5,
              backgroundColor: theme.panelDim,
              color: theme.fg,
            }}
          >
            {` ${stripTags(inner)} `}
          </Text>
        );
      } else if (tag === "a") {
        const hrefMatch = attrs.match(/href=["']([^"']+)["']/i);
        const href = hrefMatch ? decodeEntities(hrefMatch[1]) : "";
        nodes.push(
          <Text
            key={`${baseKey}-a${idx++}`}
            style={{ color: theme.accent, textDecorationLine: "underline" }}
            onPress={() => {
              if (href && /^https?:\/\//i.test(href)) Linking.openURL(href).catch(() => {});
            }}
          >
            {stripTags(inner)}
          </Text>
        );
      }
    }
    last = tokenRe.lastIndex;
  }

  if (last < raw.length) {
    const tail = stripTags(raw.slice(last));
    if (tail) nodes.push(<Text key={`${baseKey}-e${idx++}`}>{tail}</Text>);
  }
  return nodes;
}

export const RichHtml: React.FC<RichHtmlProps> = ({ html, theme, serverUrl, token }) => {
  const blocks: React.ReactNode[] = [];
  const blockRe = /<(h[1-6]|p|pre|ul|ol|blockquote|table|hr|img)([^>]*)>([\s\S]*?)<\/\1>|<(hr|img)([^>]*)\/?>/gi;
  let last = 0;
  let m: RegExpExecArray | null;
  let idx = 0;

  while ((m = blockRe.exec(html)) !== null) {
    if (m.index > last) {
      const between = html.slice(last, m.index).trim();
      if (between && stripTags(between).trim()) {
        blocks.push(
          <Text key={`p-${idx++}`} style={[styles.prose, { color: theme.fg }]}>
            {renderInline(between, theme, `raw-${idx}`)}
          </Text>
        );
      }
    }

    const tag = (m[1] || m[4] || "").toLowerCase();
    const attrs = m[2] || m[5] || "";
    const inner = m[3] || "";

    if (tag === "hr") {
      blocks.push(<View key={`hr-${idx++}`} style={[styles.hr, { backgroundColor: theme.border }]} />);
    } else if (tag === "img") {
      const srcM = attrs.match(/src=["']([^"']+)["']/i);
      const uri = srcM ? resolveMediaUrl(serverUrl, decodeEntities(srcM[1]), token) : null;
      if (uri) {
        blocks.push(<Image key={`img-${idx++}`} source={{ uri }} style={styles.img} resizeMode="contain" />);
      }
    } else if (tag.startsWith("h")) {
      const level = Number(tag[1]) || 3;
      const size = level === 1 ? 20 : level === 2 ? 18 : 16;
      blocks.push(
        <Text key={`h-${idx++}`} style={[styles.heading, { fontSize: size, color: theme.fg }]}>
          {renderInline(inner, theme, `h-${idx}`)}
        </Text>
      );
    } else if (tag === "pre") {
      blocks.push(
        <ScrollView
          key={`pre-${idx++}`}
          horizontal
          style={[styles.pre, { backgroundColor: theme.panelDim, borderColor: theme.ruleSoft }]}
        >
          <Text style={[styles.code, { color: theme.fg }]} selectable>
            {stripTags(inner).replace(/^\n|\n$/g, "")}
          </Text>
        </ScrollView>
      );
    } else if (tag === "blockquote") {
      blocks.push(
        <View key={`q-${idx++}`} style={[styles.quote, { borderLeftColor: theme.border }]}>
          <Text style={[styles.prose, { color: theme.inkSoft }]}>
            {renderInline(inner, theme, `q-${idx}`)}
          </Text>
        </View>
      );
    } else if (tag === "ul" || tag === "ol") {
      const items: string[] = [];
      const liRe = /<li[^>]*>([\s\S]*?)<\/li>/gi;
      let lm: RegExpExecArray | null;
      while ((lm = liRe.exec(inner)) !== null) items.push(lm[1]);
      blocks.push(
        <View key={`list-${idx++}`} style={styles.list}>
          {items.map((item, li) => (
            <View key={li} style={styles.liRow}>
              <Text style={[styles.liBullet, { color: theme.dim }]}>
                {tag === "ol" ? `${li + 1}.` : "-"}
              </Text>
              <Text style={[styles.prose, { flex: 1, color: theme.fg }]} selectable>
                {renderInline(item, theme, `li-${idx}-${li}`)}
              </Text>
            </View>
          ))}
        </View>
      );
    } else if (tag === "table") {
      const rows: string[][] = [];
      const trRe = /<tr[^>]*>([\s\S]*?)<\/tr>/gi;
      let trm: RegExpExecArray | null;
      while ((trm = trRe.exec(inner)) !== null) {
        const cells: string[] = [];
        const cellRe = /<(?:th|td)[^>]*>([\s\S]*?)<\/(?:th|td)>/gi;
        let cm: RegExpExecArray | null;
        while ((cm = cellRe.exec(trm[1])) !== null) cells.push(stripTags(cm[1]).trim());
        if (cells.length > 0) rows.push(cells);
      }
      blocks.push(
        <ScrollView key={`tbl-${idx++}`} horizontal style={{ marginVertical: 6 }}>
          <View style={[styles.table, { borderColor: theme.border }]}>
            {rows.map((cells, ri) => (
              <View
                key={ri}
                style={[
                  styles.tr,
                  {
                    borderBottomColor: theme.ruleSoft,
                    backgroundColor: ri === 0 ? theme.panelDim : "transparent",
                  },
                ]}
              >
                {cells.map((cell, ci) => (
                  <Text
                    key={ci}
                    style={[
                      styles.td,
                      {
                        color: theme.fg,
                        fontWeight: ri === 0 ? "600" : "400",
                        borderRightColor: theme.ruleSoft,
                      },
                    ]}
                  >
                    {cell}
                  </Text>
                ))}
              </View>
            ))}
          </View>
        </ScrollView>
      );
    } else {
      const imgM = inner.match(/<img[^>]*src=["']([^"']+)["'][^>]*>/i);
      if (imgM) {
        const uri = resolveMediaUrl(serverUrl, decodeEntities(imgM[1]), token);
        if (uri) blocks.push(<Image key={`pimg-${idx++}`} source={{ uri }} style={styles.img} resizeMode="contain" />);
      }
      if (stripTags(inner).trim()) {
        blocks.push(
          <Text key={`p-${idx++}`} style={[styles.prose, { color: theme.fg }]} selectable>
            {renderInline(inner, theme, `p-${idx}`)}
          </Text>
        );
      }
    }

    last = blockRe.lastIndex;
  }

  if (last < html.length) {
    const rest = html.slice(last).trim();
    if (rest && stripTags(rest).trim()) {
      blocks.push(
        <Text key={`tail-${idx++}`} style={[styles.prose, { color: theme.fg }]} selectable>
          {renderInline(rest, theme, `tail-${idx}`)}
        </Text>
      );
    }
  }

  return <View style={styles.wrap}>{blocks}</View>;
};

const styles = StyleSheet.create({
  wrap: { gap: 8 },
  prose: { fontFamily: FONTS.serif, fontSize: 16, lineHeight: 24 },
  heading: { fontFamily: FONTS.serif, fontWeight: "600", marginTop: 8, marginBottom: 2, lineHeight: 24 },
  pre: { padding: 10, borderWidth: StyleSheet.hairlineWidth, borderRadius: 4, marginVertical: 4 },
  code: { fontFamily: FONTS.mono, fontSize: 12, lineHeight: 18 },
  quote: { borderLeftWidth: 2, paddingLeft: 12, marginVertical: 4 },
  list: { gap: 4, marginVertical: 2 },
  liRow: { flexDirection: "row", alignItems: "flex-start", gap: 8, paddingLeft: 4 },
  liBullet: { fontFamily: FONTS.mono, fontSize: 13, lineHeight: 24, width: 16 },
  hr: { height: StyleSheet.hairlineWidth, marginVertical: 8 },
  img: { width: "100%", height: 220, borderRadius: 4, marginVertical: 4 },
  table: { borderWidth: StyleSheet.hairlineWidth },
  tr: { flexDirection: "row", borderBottomWidth: StyleSheet.hairlineWidth },
  td: { fontFamily: FONTS.mono, fontSize: 12, paddingHorizontal: 8, paddingVertical: 5, minWidth: 90, borderRightWidth: StyleSheet.hairlineWidth },
});
