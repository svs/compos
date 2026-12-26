import React, { useEffect, useRef, useState } from "react";
import {
  ActivityIndicator,
  FlatList,
  Modal,
  Platform,
  Pressable,
  ScrollView,
  StyleSheet,
  Text,
  TextInput,
  View,
} from "react-native";
import { AppTheme, FONTS } from "./theme";
import type {
  ConnectionStatus,
  MinibufferState,
  SheetKind,
  SheetSection,
  TransientState,
} from "./types";

const TITLES: Record<SheetKind, string> = {
  chats: "Chats",
  apps: "Apps",
  buffers: "Buffers",
  groups: "Groups",
};

const HINTS: Record<SheetKind, string> = {
  chats: "Find a chat",
  apps: "Find an app",
  buffers: "Find a buffer",
  groups: "Find a group",
};

export const PickerSheet: React.FC<{
  sheet: SheetKind | null;
  filter: string;
  sections: SheetSection[];
  loading: boolean;
  theme: AppTheme;
  onFilter: (q: string) => void;
  onPick: (id: string) => void;
  onClose: () => void;
  onCloseChat: (id: string) => void;
  onNav: (to: "new" | "new-group" | "llm-configure") => void;
}> = ({ sheet, filter, sections, loading, theme, onFilter, onPick, onClose, onCloseChat, onNav }) => {
  if (!sheet) return null;

  const flatRows: Array<{ kind: "section"; title: string } | { kind: "row"; row: SheetSection["rows"][number] }> = [];
  for (const s of sections) {
    if (s.title) flatRows.push({ kind: "section", title: s.title });
    for (const r of s.rows) flatRows.push({ kind: "row", row: r });
  }

  return (
    <View style={styles.pickerLayer}>
      <Pressable style={{ flex: 1 }} onPress={onClose} />
      <View
        style={[
          styles.sheetBox,
          { backgroundColor: theme.bg, borderTopColor: theme.fg },
        ]}
      >
          <View style={[styles.sheetHead, { borderBottomColor: theme.border, backgroundColor: theme.surface }]}>
            <Text style={[styles.sheetTitle, { color: theme.fg }]}>{TITLES[sheet]}</Text>
            <View style={styles.headActions}>
              {sheet === "chats" ? (
                <>
                  <Pressable onPress={() => onNav("new")} style={[styles.smallBtn, { borderColor: theme.border }]}>
                    <Text style={[styles.smallBtnText, { color: theme.accent }]}>+ NEW</Text>
                  </Pressable>
                  <Pressable onPress={() => onNav("llm-configure")} style={[styles.smallBtn, { borderColor: theme.border }]}>
                    <Text style={[styles.smallBtnText, { color: theme.dim }]}>LLM</Text>
                  </Pressable>
                </>
              ) : null}
              {sheet === "groups" ? (
                <Pressable onPress={() => onNav("new-group")} style={[styles.smallBtn, { borderColor: theme.border }]}>
                  <Text style={[styles.smallBtnText, { color: theme.accent }]}>+ GROUP</Text>
                </Pressable>
              ) : null}
              <Pressable onPress={onClose} style={[styles.smallBtn, { borderColor: theme.border }]}>
                <Text style={[styles.smallBtnText, { color: theme.dim }]}>DONE</Text>
              </Pressable>
            </View>
          </View>

          <View style={[styles.searchWrap, { borderBottomColor: theme.ruleSoft }]}>
            <TextInput
              value={filter}
              onChangeText={onFilter}
              placeholder={HINTS[sheet]}
              placeholderTextColor={theme.dim}
              style={[styles.searchInput, { color: theme.fg }]}
              autoCapitalize="none"
              autoCorrect={false}
              returnKeyType="go"
              onSubmitEditing={() => {
                const first = flatRows.find((x) => x.kind === "row");
                if (first && first.kind === "row") onPick(first.row.id);
              }}
            />
          </View>

          {loading ? (
            <ActivityIndicator style={{ marginVertical: 24 }} color={theme.accent} />
          ) : (
            <FlatList
              data={flatRows}
              keyExtractor={(item, i) => (item.kind === "section" ? `s-${i}` : `r-${item.row.id}-${i}`)}
              keyboardShouldPersistTaps="handled"
              renderItem={({ item }) => {
                if (item.kind === "section") {
                  return (
                    <Text style={[styles.sectionHead, { color: theme.inkSoft, backgroundColor: theme.panelDim }]}>
                      {item.title}
                    </Text>
                  );
                }
                const r = item.row;
                return (
                  <View
                    style={[
                      styles.rowItem,
                      {
                        borderBottomColor: theme.ruleSoft,
                        backgroundColor: r.current ? theme.surface : "transparent",
                        borderLeftColor: r.current ? theme.accent : "transparent",
                      },
                    ]}
                  >
                    <Pressable style={{ flex: 1 }} onPress={() => onPick(r.id)}>
                      <Text style={[styles.rowLabel, { color: theme.fg }]} numberOfLines={1}>
                        {r.label}
                      </Text>
                      {r.sub || r.state ? (
                        <Text style={[styles.rowSub, { color: theme.dim }]} numberOfLines={1}>
                          {r.sub}
                          {r.state ? (
                            <Text style={{ color: r.activity === "working" ? theme.good : theme.warn, fontWeight: "600" }}>
                              {" "}{r.state}
                            </Text>
                          ) : null}
                        </Text>
                      ) : null}
                    </Pressable>
                    {sheet === "chats" ? (
                      <Pressable onPress={() => onCloseChat(r.id)} style={styles.rowClose}>
                        <Text style={{ color: theme.dim, fontFamily: FONTS.mono, fontSize: 15 }}>x</Text>
                      </Pressable>
                    ) : null}
                  </View>
                );
              }}
              ListEmptyComponent={
                <Text style={{ color: theme.dim, fontFamily: FONTS.mono, fontSize: 12, textAlign: "center", padding: 24 }}>
                  No matches
                </Text>
              }
            />
          )}
      </View>
    </View>
  );
};

export const MinibufferSheet: React.FC<{
  mb: MinibufferState | null;
  theme: AppTheme;
  onKey: (k: string) => void;
  onKeys: (ks: string[]) => void;
  onPick: (i: number) => void;
  onTab: (i: number) => void;
}> = ({ mb, theme, onKey, onKeys, onPick, onTab }) => {
  const [text, setText] = useState(mb?.input || "");
  const lastRef = useRef(mb?.input || "");
  const promptRef = useRef(mb?.prompt || "");

  useEffect(() => {
    if (!mb) return;
    if (mb.prompt !== promptRef.current) {
      promptRef.current = mb.prompt;
      setText(mb.input || "");
      lastRef.current = mb.input || "";
    }
  }, [mb]);

  if (!mb) return null;

  const handleChange = (now: string) => {
    setText(now);
    const prev = lastRef.current;
    let common = 0;
    while (common < now.length && common < prev.length && now[common] === prev[common]) common++;
    const ks: string[] = [];
    for (let i = common; i < prev.length; i++) ks.push("DEL");
    for (const ch of Array.from(now.slice(common))) ks.push(ch === " " ? "SPC" : ch);
    lastRef.current = now;
    if (ks.length > 0) onKeys(ks);
  };

  return (
    <Modal visible animationType="slide" transparent onRequestClose={() => onKey("C-g")}>
      <View style={styles.scrim}>
        <Pressable style={{ flex: 1 }} onPress={() => onKey("C-g")} />
        <View
          style={[
            styles.sheetBox,
            Platform.OS === "web" && styles.webSheet,
            { backgroundColor: theme.bg, borderTopColor: theme.fg },
          ]}
        >
          <View style={[styles.sheetHead, { borderBottomColor: theme.border, backgroundColor: theme.surface }]}>
            <Text style={[styles.sheetTitle, { color: theme.fg, flex: 1 }]} numberOfLines={1}>
              {mb.prompt.replace(/:\s*$/, "")}
            </Text>
            <Pressable onPress={() => onKey("C-g")} style={[styles.smallBtn, { borderColor: theme.border }]}>
              <Text style={[styles.smallBtnText, { color: theme.dim }]}>CANCEL</Text>
            </Pressable>
          </View>

          {mb.tabs && mb.tabs.length > 0 ? (
            <ScrollView horizontal showsHorizontalScrollIndicator={false} contentContainerStyle={styles.mbTabs}>
              {mb.tabs.map((t, i) =>
                t.label ? (
                  <Pressable
                    key={i}
                    onPress={() => onTab(i)}
                    style={[
                      styles.tabItem,
                      { borderBottomColor: t.current ? theme.accent : "transparent" },
                    ]}
                  >
                    <Text style={[styles.smallBtnText, { color: t.current ? theme.fg : theme.dim }]}>
                      {t.label}
                    </Text>
                  </Pressable>
                ) : null
              )}
            </ScrollView>
          ) : null}

          <View style={[styles.mbInputRow, { borderBottomColor: theme.ruleSoft }]}>
            <TextInput
              value={text}
              onChangeText={handleChange}
              placeholder="Type to filter..."
              placeholderTextColor={theme.dim}
              style={[styles.searchInput, { flex: 1, color: theme.fg }]}
              autoFocus
              autoCapitalize="none"
              autoCorrect={false}
              returnKeyType="done"
              onSubmitEditing={() => onKey("RET")}
            />
            <Pressable onPress={() => onKey("RET")} style={[styles.okBtn, { backgroundColor: theme.fg }]}>
              <Text style={[styles.smallBtnText, { color: theme.bg }]}>OK</Text>
            </Pressable>
          </View>

          <FlatList
            data={mb.candidates}
            keyExtractor={(_, i) => `c-${i}`}
            keyboardShouldPersistTaps="handled"
            renderItem={({ item, index }) => {
              if (item.kind === "separator") {
                return (
                  <Text style={[styles.sectionHead, { color: theme.inkSoft, backgroundColor: theme.panelDim }]}>
                    {item.label}
                  </Text>
                );
              }
              return (
                <Pressable
                  onPress={() => onPick(index)}
                  style={[
                    styles.rowItem,
                    {
                      borderBottomColor: theme.ruleSoft,
                      backgroundColor: item.selected ? theme.surface : "transparent",
                      borderLeftColor: item.selected ? theme.accent : "transparent",
                    },
                  ]}
                >
                  <View style={{ flex: 1 }}>
                    <Text style={[styles.rowLabel, { color: theme.fg }]}>{item.label}</Text>
                    {item.hint ? (
                      <Text style={[styles.rowSub, { color: theme.dim }]} numberOfLines={1}>
                        {item.hint}
                      </Text>
                    ) : null}
                  </View>
                </Pressable>
              );
            }}
          />
        </View>
      </View>
    </Modal>
  );
};

export const TransientSheet: React.FC<{
  transient: TransientState | null;
  theme: AppTheme;
  onPick: (i: number) => void;
  onCancel: () => void;
}> = ({ transient, theme, onPick, onCancel }) => {
  if (!transient || !transient.groups?.length) return null;

  return (
    <Modal visible animationType="slide" transparent onRequestClose={onCancel}>
      <View style={styles.scrim}>
        <Pressable style={{ flex: 1 }} onPress={onCancel} />
        <View
          style={[
            styles.sheetBox,
            Platform.OS === "web" && styles.webSheet,
            { backgroundColor: theme.bg, borderTopColor: theme.fg },
          ]}
        >
          <View style={[styles.sheetHead, { borderBottomColor: theme.border, backgroundColor: theme.surface }]}>
            <Text style={[styles.sheetTitle, { color: theme.fg }]}>{transient.title || "Menu"}</Text>
            <Pressable onPress={onCancel} style={[styles.smallBtn, { borderColor: theme.border }]}>
              <Text style={[styles.smallBtnText, { color: theme.dim }]}>CANCEL</Text>
            </Pressable>
          </View>
          <ScrollView>
            {transient.groups.map((g, gi) => (
              <View key={gi}>
                {g.title ? (
                  <Text style={[styles.sectionHead, { color: theme.inkSoft, backgroundColor: theme.panelDim }]}>
                    {g.title}
                  </Text>
                ) : null}
                {g.items.map((item, ii) => (
                  <Pressable
                    key={ii}
                    onPress={() => onPick(item.index)}
                    style={[
                      styles.rowItem,
                      {
                        borderBottomColor: theme.ruleSoft,
                        backgroundColor: item.selected || item.active ? theme.surface : "transparent",
                        borderLeftColor: item.selected || item.active ? theme.accent : "transparent",
                      },
                    ]}
                  >
                    {item.key ? (
                      <Text style={[styles.keyBadge, { color: theme.accent, borderColor: theme.border }]}>
                        {item.key}
                      </Text>
                    ) : null}
                    <View style={{ flex: 1 }}>
                      <Text style={[styles.rowLabel, { color: theme.fg }]}>{item.description}</Text>
                      {item.value ? <Text style={[styles.rowSub, { color: theme.dim }]}>{item.value}</Text> : null}
                    </View>
                  </Pressable>
                ))}
              </View>
            ))}
          </ScrollView>
        </View>
      </View>
    </Modal>
  );
};

export const ConnectModal: React.FC<{
  visible: boolean;
  serverUrl: string;
  status: ConnectionStatus;
  error: string | null;
  theme: AppTheme;
  onSave: (url: string) => void;
  onScanQr: () => void;
  onClose?: () => void;
}> = ({ visible, serverUrl, status, error, theme, onSave, onScanQr, onClose }) => {
  const [val, setVal] = useState(serverUrl || "http://100.");
  useEffect(() => {
    if (serverUrl) setVal(serverUrl);
  }, [serverUrl]);

  return (
    <Modal visible={visible} animationType="fade" transparent onRequestClose={onClose}>
      <View style={[styles.scrim, { justifyContent: "center", alignItems: "center", padding: 20 }]}>
        <View style={[styles.connectCard, { backgroundColor: theme.bg, borderColor: theme.fg }]}>
          <Text style={[styles.sheetTitle, { color: theme.fg }]}>Connect to compos</Text>
          <Text style={[styles.rowSub, { color: theme.dim, marginTop: 6 }]}>
            Enter your daemon URL (e.g. http://100.x.y.z:4104) or pair with M-x pair.
          </Text>
          <TextInput
            value={val}
            onChangeText={setVal}
            placeholder="http://100.x.y.z:4104"
            placeholderTextColor={theme.dim}
            autoCapitalize="none"
            autoCorrect={false}
            keyboardType="url"
            style={[styles.urlInput, { color: theme.fg, backgroundColor: theme.surface, borderColor: theme.border }]}
          />
          {error ? <Text style={{ color: theme.bad, fontFamily: FONTS.mono, marginTop: 8, fontSize: 12 }}>{error}</Text> : null}
          <Text style={{ color: theme.dim, fontFamily: FONTS.mono, marginTop: 6, fontSize: 11 }}>STATUS: {status.toUpperCase()}</Text>
          <View style={{ flexDirection: "row", justifyContent: "space-between", alignItems: "center", gap: 10, marginTop: 18 }}>
            <Pressable onPress={onScanQr} style={[styles.smallBtn, { borderColor: theme.accent, paddingVertical: 9 }]}>
              <Text style={[styles.smallBtnText, { color: theme.accent }]}>
                {Platform.OS === "web" ? "PAIR URI" : "SCAN QR"}
              </Text>
            </Pressable>
            <View style={{ flexDirection: "row", gap: 8 }}>
              {onClose ? (
                <Pressable onPress={onClose} style={[styles.smallBtn, { borderColor: theme.border, paddingVertical: 9 }]}>
                  <Text style={[styles.smallBtnText, { color: theme.dim }]}>CLOSE</Text>
                </Pressable>
              ) : null}
              <Pressable onPress={() => onSave(val)} style={[styles.okBtn, { backgroundColor: theme.fg }]}>
                <Text style={[styles.smallBtnText, { color: theme.bg }]}>CONNECT</Text>
              </Pressable>
            </View>
          </View>
        </View>
      </View>
    </Modal>
  );
};

const styles = StyleSheet.create({
  pickerLayer: {
    position: "absolute",
    top: 0,
    left: 0,
    right: 0,
    bottom: 0,
    zIndex: 20,
    backgroundColor: "rgba(10,10,12,0.34)",
    justifyContent: "flex-end",
  },
  scrim: { flex: 1, backgroundColor: "rgba(10,10,12,0.34)", justifyContent: "flex-end", alignItems: "center" },
  sheetBox: {
    width: "100%",
    maxHeight: "84%",
    minHeight: "45%",
    borderTopWidth: 1,
    overflow: "hidden",
  },
  webSheet: { maxWidth: 460 },
  sheetHead: {
    flexDirection: "row",
    alignItems: "center",
    justifyContent: "space-between",
    paddingHorizontal: 14,
    paddingVertical: 12,
    borderBottomWidth: StyleSheet.hairlineWidth,
  },
  sheetTitle: { fontFamily: FONTS.serif, fontSize: 19 },
  headActions: { flexDirection: "row", alignItems: "center", gap: 8 },
  smallBtn: { paddingHorizontal: 10, paddingVertical: 6, borderWidth: 1 },
  smallBtnText: { fontFamily: FONTS.mono, fontSize: 10.5, letterSpacing: 0.9, fontWeight: "600" },
  searchWrap: { paddingHorizontal: 14, paddingVertical: 4, borderBottomWidth: StyleSheet.hairlineWidth },
  mbInputRow: { flexDirection: "row", gap: 8, paddingHorizontal: 14, paddingVertical: 6, borderBottomWidth: StyleSheet.hairlineWidth, alignItems: "center" },
  mbTabs: { flexDirection: "row", gap: 14, paddingHorizontal: 14 },
  tabItem: { paddingVertical: 10, borderBottomWidth: 2 },
  searchInput: {
    height: 40,
    fontFamily: FONTS.mono,
    fontSize: 14,
  },
  urlInput: {
    height: 40,
    borderWidth: 1,
    paddingHorizontal: 12,
    fontFamily: FONTS.mono,
    fontSize: 14,
    marginTop: 12,
  },
  okBtn: { paddingHorizontal: 14, paddingVertical: 9 },
  sectionHead: {
    paddingHorizontal: 14,
    paddingVertical: 7,
    fontFamily: FONTS.mono,
    fontSize: 10,
    fontWeight: "600",
    letterSpacing: 1.5,
    textTransform: "uppercase",
  },
  rowItem: {
    flexDirection: "row",
    alignItems: "center",
    paddingHorizontal: 14,
    paddingVertical: 12,
    borderBottomWidth: StyleSheet.hairlineWidth,
    borderLeftWidth: 3,
    gap: 10,
  },
  rowLabel: { fontFamily: FONTS.serif, fontSize: 16, lineHeight: 20 },
  rowSub: { fontFamily: FONTS.mono, fontSize: 11, marginTop: 3 },
  rowClose: { padding: 8 },
  keyBadge: {
    fontFamily: FONTS.mono,
    fontSize: 11,
    fontWeight: "700",
    paddingHorizontal: 6,
    paddingVertical: 2,
    borderWidth: 1,
  },
  connectCard: { width: "100%", maxWidth: 420, borderWidth: 1, padding: 18 },
});
