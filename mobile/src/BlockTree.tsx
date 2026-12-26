import React, { useState } from "react";
import {
  Image,
  Linking,
  Pressable,
  ScrollView,
  StyleSheet,
  Text,
  View,
} from "react-native";
import { resolveMediaUrl } from "./client";
import { RichHtml } from "./RichHtml";
import { AppTheme, FONTS, styleForClass } from "./theme";
import type { BlockNode, FacesMap } from "./types";

export interface BlockTreeProps {
  blocks: BlockNode[];
  faces: FacesMap;
  theme: AppTheme;
  serverUrl: string;
  token?: string;
  verbosity?: "summary" | "info" | "log";
  onClick: (clickId: string) => void;
  compact?: boolean;
}

function hasClass(cls: string | undefined, needle: string): boolean {
  if (!cls) return false;
  return cls.split(/\s+/).includes(needle);
}

function extractText(node: BlockNode): string {
  const parts: string[] = [];
  if (node.text) parts.push(node.text);
  if (node.segs) {
    for (const [, t] of node.segs) parts.push(t);
  }
  if (node.children) {
    for (const c of node.children) parts.push(extractText(c));
  }
  return parts.join(" ").replace(/\s+/g, " ").trim();
}

function filterVisibleChildren(children: BlockNode[], verbosity: "summary" | "info" | "log"): BlockNode[] {
  const kept = children.filter((c) => {
    if (c.input) return false;
    if (hasClass(c.class, "ag-inputrow")) return false;
    if (verbosity !== "log" && hasClass(c.class, "ag-thought") && !hasClass(c.class, "ag-event")) return false;
    if (verbosity === "summary" && c.tag === "c-toolcall") return false;
    return true;
  });

  if (verbosity === "log") return kept;

  const out: BlockNode[] = [];
  for (let i = 0; i < kept.length; i++) {
    const cur = kept[i];
    const next = kept[i + 1];
    if (cur.tag === "c-toolcall" && next && next.tag === "c-toolcall") {
      continue;
    }
    out.push(cur);
  }
  return out;
}

function renderSegs(
  node: BlockNode,
  faces: FacesMap,
  theme: AppTheme,
  extraStyle?: object
) {
  const baseStyle = [styles.bodyText, styleForClass(node.class, faces, theme), extraStyle];
  if (node.segs && node.segs.length > 0) {
    return (
      <Text style={baseStyle}>
        {node.segs.map(([cls, txt], i) => (
          <Text key={i} style={styleForClass(cls, faces, theme)}>
            {txt}
          </Text>
        ))}
        {node.text ? node.text : null}
      </Text>
    );
  }
  if (node.text) {
    return <Text style={baseStyle}>{node.text}</Text>;
  }
  return null;
}

interface NodeProps {
  node: BlockNode;
  faces: FacesMap;
  theme: AppTheme;
  serverUrl: string;
  token?: string;
  verbosity?: "summary" | "info" | "log";
  onClick: (clickId: string) => void;
  compact?: boolean;
}

const DisclosureNode: React.FC<NodeProps> = ({ node, faces, theme, serverUrl, token, verbosity, onClick }) => {
  const [open, setOpen] = useState(!!node.open);
  const children = node.children || [];
  const summaryNode = children.find((c) => c.tag === "summary" || hasClass(c.class, "c-fold-head"));
  const rest = children.filter((c) => c !== summaryNode);
  const isTool = hasClass(node.class, "ag-tool");

  return (
    <View
      style={[
        isTool ? styles.toolFold : styles.foldCard,
        {
          borderColor: isTool ? "transparent" : theme.ruleSoft,
          backgroundColor: isTool ? "transparent" : theme.surface,
        },
      ]}
    >
      <Pressable
        onPress={() => {
          setOpen((v) => !v);
          if (summaryNode?.click) onClick(summaryNode.click);
        }}
        style={isTool ? styles.toolHead : styles.foldHead}
      >
        <Text style={[styles.foldCaret, { color: theme.dim }]}>{open ? "v" : ">"}</Text>
        <View style={{ flex: 1 }}>
          {summaryNode ? (
            <Text
              style={[
                isTool ? styles.toolTitle : styles.foldTitle,
                { color: isTool ? theme.dim : theme.fg },
              ]}
              numberOfLines={1}
            >
              {extractText(summaryNode)}
            </Text>
          ) : (
            <Text style={[styles.foldTitle, { color: theme.fg }]}>{node.text || "Details"}</Text>
          )}
        </View>
      </Pressable>
      {open && rest.length > 0 ? (
        <View style={[styles.foldBody, { borderTopColor: theme.ruleSoft }]}>
          {rest.map((child, i) => (
            <BlockItem key={i} node={child} faces={faces} theme={theme} serverUrl={serverUrl} token={token} verbosity={verbosity} onClick={onClick} />
          ))}
        </View>
      ) : null}
    </View>
  );
};

const BlockItem: React.FC<NodeProps> = ({ node, faces, theme, serverUrl, token, verbosity = "info", onClick, compact }) => {
  if (node.input) return null;
  const tag = node.tag || "div";
  const cls = node.class || "";

  if (hasClass(cls, "ag-inputrow")) return null;
  if (verbosity !== "log" && hasClass(cls, "ag-thought") && !hasClass(cls, "ag-event")) return null;
  if (verbosity === "summary" && tag === "c-toolcall") return null;

  const rawChildren = node.children || [];
  const children = tag === "c-transcript" || hasClass(cls, "ag-scroll")
    ? filterVisibleChildren(rawChildren, verbosity)
    : rawChildren;
  const href = node.attrs?.href;

  const handlePress = () => {
    if (node.click) onClick(node.click);
    else if (href && /^https?:\/\//i.test(href)) Linking.openURL(href).catch(() => {});
  };
  const clickable = !!(node.click || (href && /^https?:\/\//i.test(href)));

  // Collapsible disclosure
  if (tag === "details") {
    return <DisclosureNode node={node} faces={faces} theme={theme} serverUrl={serverUrl} token={token} verbosity={verbosity} onClick={onClick} />;
  }

  // Rendered markdown / HTML prose -> native editorial React Native typography
  if (node.html) {
    return <RichHtml html={node.html} theme={theme} serverUrl={serverUrl} token={token} />;
  }

  // Images and avatars
  if (tag === "img" || node.file) {
    const uri = resolveMediaUrl(serverUrl, node.attrs?.src || node.file, token);
    if (!uri) return null;
    const isAvatar = hasClass(cls, "ats-card-avatar") || hasClass(cls, "c-avatar");
    const isQr = hasClass(cls, "pair-qr-img");
    return (
      <Image
        source={{ uri }}
        style={isAvatar ? styles.avatar : isQr ? styles.qrImg : styles.image}
        resizeMode={isAvatar ? "cover" : "contain"}
      />
    );
  }

  // Editorial underlined tab strip (ATS sections, status filters, detail tabs)
  if (tag === "c-tabs" || hasClass(cls, "c-tabs")) {
    return (
      <ScrollView
        horizontal
        showsHorizontalScrollIndicator={false}
        contentContainerStyle={styles.tabsRow}
      >
        {children.map((child, i) => {
          const active = hasClass(child.class, "c-tab-on") || child.attrs?.selected === "true";
          const label = extractText(child);
          return (
            <Pressable
              key={i}
              onPress={() => child.click && onClick(child.click)}
              style={[
                styles.tabItem,
                { borderBottomColor: active ? theme.accent : "transparent" },
              ]}
            >
              <Text
                style={[
                  styles.tabText,
                  { color: active ? theme.fg : theme.dim, fontWeight: active ? "600" : "500" },
                ]}
                numberOfLines={1}
              >
                {label}
              </Text>
            </Pressable>
          );
        })}
      </ScrollView>
    );
  }

  // Action bar or question answer buttons
  if (tag === "c-actions" || tag === "c-answers" || hasClass(cls, "c-actions") || hasClass(cls, "c-keys-bar") || hasClass(cls, "ag-question-answers")) {
    return (
      <View style={styles.actionsRow}>
        {children.map((child, i) => (
          <BlockItem key={i} node={child} faces={faces} theme={theme} serverUrl={serverUrl} token={token} verbosity={verbosity} onClick={onClick} compact />
        ))}
      </View>
    );
  }

  // Action / Answer button
  if (tag === "button" || tag === "c-action" || hasClass(cls, "c-action") || hasClass(cls, "ag-btn")) {
    const label = extractText(node);
    const lower = label.toLowerCase();
    const isPrimary = hasClass(cls, "primary") || hasClass(cls, "answer");
    const isGood = lower.includes("approve") || hasClass(cls, "good");
    const isBad = lower.includes("reject") || lower.includes("delete") || lower.includes("revoke") || lower.includes("abort") || hasClass(cls, "bad");

    const bg = isPrimary
      ? theme.fg
      : isGood
        ? theme.goodBg
        : isBad
          ? theme.badBg
          : theme.surface;
    const border = isPrimary
      ? theme.fg
      : isGood
        ? theme.good
        : isBad
          ? theme.bad
          : theme.border;
    const fg = isPrimary
      ? theme.bg
      : isGood
        ? theme.good
        : isBad
          ? theme.bad
          : theme.fg;

    return (
      <Pressable
        onPress={handlePress}
        style={({ pressed }) => [
          styles.actionBtn,
          { borderColor: border, backgroundColor: bg, opacity: pressed ? 0.65 : 1 },
        ]}
      >
        <Text style={[styles.actionBtnText, { color: fg }]} numberOfLines={1}>
          {label}
        </Text>
      </Pressable>
    );
  }

  // Interactive chat question / permission / plan cards (warm sand, matching mobile.css)
  if (tag === "c-question" || tag === "c-permission" || tag === "c-plan" || hasClass(cls, "ag-question") || hasClass(cls, "ag-perm")) {
    return (
      <View style={[styles.questionCard, { backgroundColor: theme.sand, borderColor: theme.border }]}>
        {renderSegs(node, faces, theme, { fontWeight: "600", color: theme.fg })}
        {children.map((c, i) => (
          <BlockItem key={i} node={c} faces={faces} theme={theme} serverUrl={serverUrl} token={token} verbosity={verbosity} onClick={onClick} />
        ))}
      </View>
    );
  }

  // User message: right-aligned paper-on-ink bubble, no label (matching mobile.css:240-248)
  if (tag === "c-user" || hasClass(cls, "ag-user")) {
    const contentKids = children.filter((c) => !hasClass(c.class, "ag-label"));
    const imgs = contentKids.filter((c) => c.tag === "img" || hasClass(c.class, "ag-image-img") || c.file);
    const textKids = contentKids.filter((c) => !imgs.includes(c));
    const userText = [node.text || "", ...textKids.map(extractText)].filter(Boolean).join("\n").trim();

    return (
      <View style={styles.userRow}>
        {imgs.map((im, i) => (
          <BlockItem key={`im-${i}`} node={im} faces={faces} theme={theme} serverUrl={serverUrl} token={token} verbosity={verbosity} onClick={onClick} />
        ))}
        {userText ? (
          <View style={[styles.userBubble, { backgroundColor: theme.fg }]}>
            <Text style={[styles.userText, { color: theme.bg }]} selectable>
              {userText}
            </Text>
          </View>
        ) : null}
      </View>
    );
  }

  // Agent turn: clean editorial flow, no box
  if (tag === "c-agent" || hasClass(cls, "ag-prose")) {
    return (
      <View style={styles.agentTurn}>
        {renderSegs(node, faces, theme, styles.serifText)}
        {children.map((c, i) => (
          <BlockItem key={i} node={c} faces={faces} theme={theme} serverUrl={serverUrl} token={token} verbosity={verbosity} onClick={onClick} />
        ))}
      </View>
    );
  }

  // Tool call: quiet 1-line muted disclosure
  if (tag === "c-toolcall") {
    if (children.length === 1 && children[0].tag === "details") {
      return <DisclosureNode node={{ ...children[0], open: false }} faces={faces} theme={theme} serverUrl={serverUrl} token={token} verbosity={verbosity} onClick={onClick} />;
    }
    return <DisclosureNode node={{ ...node, class: `${cls} ag-tool`, open: false }} faces={faces} theme={theme} serverUrl={serverUrl} token={token} verbosity={verbosity} onClick={onClick} />;
  }

  // Callout / assessment note (left margin rule, matching ats.scm:625)
  if (tag === "c-callout" || hasClass(cls, "c-callout")) {
    return (
      <View style={[styles.callout, { borderLeftColor: theme.warn }]}>
        {renderSegs(node, faces, theme)}
        {children.map((c, i) => (
          <BlockItem key={i} node={c} faces={faces} theme={theme} serverUrl={serverUrl} token={token} verbosity={verbosity} onClick={onClick} />
        ))}
      </View>
    );
  }

  // ATS candidate card or person header
  if (tag === "c-person-head" || hasClass(cls, "ats-card")) {
    const inner = (
      <View
        style={[
          styles.personCard,
          {
            borderColor: node.current ? theme.accent : theme.ruleSoft,
            backgroundColor: node.current ? theme.accentBg : theme.surface,
          },
        ]}
      >
        {children.map((c, i) => (
          <View key={i} style={hasClass(c.class, "ats-card-main") || c.tag === "c-person-lines" ? { flex: 1 } : undefined}>
            <BlockItem node={c} faces={faces} theme={theme} serverUrl={serverUrl} token={token} verbosity={verbosity} onClick={onClick} compact />
          </View>
        ))}
      </View>
    );
    return clickable ? <Pressable onPress={handlePress}>{inner}</Pressable> : inner;
  }

  // List rows / table rows -> clean hairline editorial rows
  if (tag === "c-grid-row" || tag === "c-list-item" || tag === "c-row" || tag === "tr") {
    const rowContent = (
      <View
        style={[
          styles.listRow,
          {
            borderBottomColor: theme.ruleSoft,
            backgroundColor: node.current ? theme.surface : "transparent",
            borderLeftColor: node.current ? theme.accent : "transparent",
          },
        ]}
      >
        {renderSegs(node, faces, theme)}
        {children.length > 0 ? (
          <View style={styles.listRowWrap}>
            {children.map((c, i) => (
              <BlockItem key={i} node={c} faces={faces} theme={theme} serverUrl={serverUrl} token={token} verbosity={verbosity} onClick={onClick} compact />
            ))}
          </View>
        ) : null}
      </View>
    );
    return clickable ? (
      <Pressable onPress={handlePress} style={({ pressed }) => ({ opacity: pressed ? 0.6 : 1 })}>
        {rowContent}
      </Pressable>
    ) : (
      rowContent
    );
  }

  // Topic divider / Headings / Titles
  if (tag === "h2" && hasClass(cls, "ag-topic")) {
    return (
      <View style={[styles.topicRow, { borderBottomColor: theme.ruleSoft }]}>
        <Text style={[styles.topicText, { color: theme.dim }]}>{extractText(node)}</Text>
      </View>
    );
  }

  if (tag === "c-title" || tag === "c-heading" || tag === "c-headline" || hasClass(cls, "c-section")) {
    const isTitle = tag === "c-title";
    const content = (
      <View style={[isTitle ? styles.titleWrap : styles.headingWrap, !isTitle && { borderBottomColor: theme.ruleSoft }]}>
        {renderSegs(node, faces, theme, {
          fontFamily: FONTS.serif,
          fontSize: isTitle ? 21 : 16,
          fontWeight: "600",
          color: clickable ? theme.accent : theme.fg,
        })}
        {children.map((c, i) => (
          <BlockItem key={i} node={c} faces={faces} theme={theme} serverUrl={serverUrl} token={token} verbosity={verbosity} onClick={onClick} compact />
        ))}
      </View>
    );
    return clickable ? <Pressable onPress={handlePress}>{content}</Pressable> : content;
  }

  // Badges / tags / chips
  if (tag === "c-badge" || tag === "c-tag" || hasClass(cls, "c-badge")) {
    const tStyle = styleForClass(cls, faces, theme);
    return (
      <View style={[styles.badge, { borderColor: theme.ruleSoft, backgroundColor: theme.panelDim }]}>
        <Text style={[styles.badgeText, tStyle]}>{extractText(node)}</Text>
      </View>
    );
  }

  if (tag === "c-chips" || tag === "c-stats") {
    return (
      <View style={styles.chipsRow}>
        {children.map((c, i) => (
          <BlockItem key={i} node={c} faces={faces} theme={theme} serverUrl={serverUrl} token={token} verbosity={verbosity} onClick={onClick} compact />
        ))}
      </View>
    );
  }

  if (tag === "c-stat") {
    return (
      <View style={[styles.statBox, { borderColor: theme.ruleSoft, backgroundColor: theme.surface }]}>
        {renderSegs(node, faces, theme)}
        {children.map((c, i) => (
          <BlockItem key={i} node={c} faces={faces} theme={theme} serverUrl={serverUrl} token={token} verbosity={verbosity} onClick={onClick} compact />
        ))}
      </View>
    );
  }

  // Code / preformatted blocks
  if (tag === "pre") {
    return (
      <ScrollView horizontal style={[styles.preBox, { backgroundColor: theme.panelDim, borderColor: theme.ruleSoft }]}>
        <Text style={[styles.monoText, { color: theme.fg }]} selectable>
          {extractText(node)}
        </Text>
      </ScrollView>
    );
  }

  // Bullets
  if (tag === "c-bullet") {
    return (
      <View style={styles.bulletRow}>
        <Text style={[styles.bodyText, { color: theme.dim, marginRight: 8 }]}>-</Text>
        <View style={{ flex: 1 }}>
          {renderSegs(node, faces, theme, styles.serifText)}
          {children.map((c, i) => (
            <BlockItem key={i} node={c} faces={faces} theme={theme} serverUrl={serverUrl} token={token} verbosity={verbosity} onClick={onClick} />
          ))}
        </View>
      </View>
    );
  }

  // Cards
  if (tag === "c-card" || hasClass(cls, "c-card")) {
    const inner = (
      <View style={[styles.card, { borderColor: node.current ? theme.accent : theme.ruleSoft, backgroundColor: theme.surface }]}>
        {renderSegs(node, faces, theme)}
        {children.map((c, i) => (
          <BlockItem key={i} node={c} faces={faces} theme={theme} serverUrl={serverUrl} token={token} verbosity={verbosity} onClick={onClick} />
        ))}
      </View>
    );
    return clickable ? <Pressable onPress={handlePress}>{inner}</Pressable> : inner;
  }

  // Quiet metadata / activity line
  if (tag === "c-meta" || hasClass(cls, "ag-meta") || hasClass(cls, "ag-status") || hasClass(cls, "ag-activity")) {
    return (
      <View style={styles.metaWrap}>
        {renderSegs(node, faces, theme, { fontFamily: FONTS.mono, fontSize: 11, color: theme.dim })}
        {children.map((c, i) => (
          <BlockItem key={i} node={c} faces={faces} theme={theme} serverUrl={serverUrl} token={token} verbosity={verbosity} onClick={onClick} compact />
        ))}
      </View>
    );
  }

  // Inline text leaves
  if (children.length === 0) {
    const textEl = renderSegs(node, faces, theme, clickable ? { color: theme.accent } : undefined);
    if (!textEl) return null;
    return clickable ? (
      <Pressable onPress={handlePress} style={{ alignSelf: "flex-start" }}>
        {textEl}
      </Pressable>
    ) : (
      textEl
    );
  }

  // Generic container fallback
  const container = (
    <View style={compact ? styles.compactStack : styles.stack}>
      {renderSegs(node, faces, theme, clickable ? { color: theme.accent } : undefined)}
      {children.map((c, i) => (
        <BlockItem key={i} node={c} faces={faces} theme={theme} serverUrl={serverUrl} token={token} verbosity={verbosity} onClick={onClick} compact={compact} />
      ))}
    </View>
  );

  return clickable ? (
    <Pressable onPress={handlePress} style={({ pressed }) => ({ opacity: pressed ? 0.65 : 1 })}>
      {container}
    </Pressable>
  ) : (
    container
  );
};

export const BlockTree: React.FC<BlockTreeProps> = ({
  blocks,
  faces,
  theme,
  serverUrl,
  token,
  verbosity = "info",
  onClick,
  compact,
}) => {
  return (
    <View style={compact ? styles.compactStack : styles.rootStack}>
      {blocks.map((b, i) => (
        <BlockItem key={i} node={b} faces={faces} theme={theme} serverUrl={serverUrl} token={token} verbosity={verbosity} onClick={onClick} compact={compact} />
      ))}
    </View>
  );
};

const styles = StyleSheet.create({
  rootStack: { gap: 6 },
  stack: { gap: 4 },
  compactStack: { gap: 2 },
  bodyText: { fontFamily: FONTS.sans, fontSize: 14, lineHeight: 20 },
  serifText: { fontFamily: FONTS.serif, fontSize: 16, lineHeight: 24 },
  monoText: { fontFamily: FONTS.mono, fontSize: 12, lineHeight: 18 },
  tabsRow: { flexDirection: "row", gap: 18, paddingHorizontal: 4 },
  tabItem: {
    paddingVertical: 9,
    borderBottomWidth: 2,
  },
  tabText: {
    fontFamily: FONTS.mono,
    fontSize: 11,
    letterSpacing: 0.9,
    textTransform: "uppercase",
  },
  actionsRow: { flexDirection: "row", flexWrap: "wrap", gap: 8, marginVertical: 6 },
  actionBtn: {
    paddingHorizontal: 12,
    paddingVertical: 8,
    borderWidth: 1,
  },
  actionBtnText: {
    fontFamily: FONTS.mono,
    fontSize: 11,
    letterSpacing: 0.9,
    textTransform: "uppercase",
    fontWeight: "600",
  },
  personCard: {
    flexDirection: "row",
    alignItems: "center",
    gap: 12,
    padding: 12,
    borderWidth: 1,
    borderRadius: 4,
  },
  avatar: { width: 36, height: 36, borderRadius: 18 },
  qrImg: { width: 220, height: 220, backgroundColor: "#fff" },
  image: { width: "100%", height: 210, borderRadius: 4 },
  listRow: {
    paddingVertical: 11,
    paddingHorizontal: 10,
    borderBottomWidth: StyleSheet.hairlineWidth,
    borderLeftWidth: 3,
  },
  listRowWrap: { flexDirection: "row", flexWrap: "wrap", gap: 8, alignItems: "center" },
  topicRow: {
    marginTop: 14,
    marginBottom: 4,
    paddingBottom: 4,
    borderBottomWidth: StyleSheet.hairlineWidth,
  },
  topicText: {
    fontFamily: FONTS.mono,
    fontSize: 10,
    letterSpacing: 1.5,
    textTransform: "uppercase",
  },
  titleWrap: { marginTop: 4, marginBottom: 4 },
  headingWrap: {
    marginTop: 14,
    marginBottom: 4,
    paddingBottom: 3,
    borderBottomWidth: StyleSheet.hairlineWidth,
  },
  badge: {
    paddingHorizontal: 7,
    paddingVertical: 2,
    borderWidth: StyleSheet.hairlineWidth,
    alignSelf: "flex-start",
  },
  badgeText: { fontFamily: FONTS.mono, fontSize: 11, fontWeight: "600" },
  chipsRow: { flexDirection: "row", flexWrap: "wrap", gap: 6, marginVertical: 4 },
  statBox: {
    paddingHorizontal: 10,
    paddingVertical: 8,
    borderWidth: StyleSheet.hairlineWidth,
    minWidth: 90,
  },
  callout: {
    borderLeftWidth: 2,
    paddingLeft: 12,
    paddingVertical: 4,
    marginVertical: 6,
  },
  card: {
    borderWidth: StyleSheet.hairlineWidth,
    padding: 12,
    gap: 6,
  },
  questionCard: {
    borderWidth: StyleSheet.hairlineWidth,
    padding: 12,
    gap: 8,
    marginVertical: 8,
  },
  userRow: {
    alignItems: "flex-end",
    marginVertical: 10,
    gap: 6,
  },
  userBubble: {
    maxWidth: "85%",
    paddingHorizontal: 13,
    paddingVertical: 9,
    borderTopLeftRadius: 14,
    borderTopRightRadius: 14,
    borderBottomLeftRadius: 14,
    borderBottomRightRadius: 3,
  },
  userText: {
    fontFamily: FONTS.mono,
    fontSize: 13,
    lineHeight: 19.5,
  },
  agentTurn: {
    marginVertical: 6,
    gap: 6,
  },
  toolFold: {
    marginVertical: 1,
    opacity: 0.78,
  },
  toolHead: {
    flexDirection: "row",
    alignItems: "center",
    gap: 6,
    paddingVertical: 3,
  },
  toolTitle: {
    fontFamily: FONTS.mono,
    fontSize: 11,
  },
  foldCard: {
    borderWidth: StyleSheet.hairlineWidth,
    marginVertical: 3,
  },
  foldHead: {
    flexDirection: "row",
    alignItems: "center",
    gap: 8,
    padding: 10,
  },
  foldCaret: { fontFamily: FONTS.mono, fontSize: 11, fontWeight: "700", width: 12 },
  foldTitle: { fontFamily: FONTS.serif, fontSize: 15, fontWeight: "600" },
  foldBody: {
    padding: 10,
    borderTopWidth: StyleSheet.hairlineWidth,
    gap: 6,
  },
  bulletRow: { flexDirection: "row", alignItems: "flex-start", paddingLeft: 4 },
  metaWrap: { marginVertical: 3 },
  preBox: { padding: 10, borderWidth: StyleSheet.hairlineWidth, marginVertical: 4 },
});
