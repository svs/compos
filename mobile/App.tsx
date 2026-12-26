import React, { useMemo, useRef, useState } from "react";
import {
  KeyboardAvoidingView,
  Platform,
  Pressable,
  RefreshControl,
  ScrollView,
  StyleSheet,
  Text,
  View,
} from "react-native";
import { StatusBar } from "expo-status-bar";
import { SafeAreaProvider, SafeAreaView } from "react-native-safe-area-context";
import { BlockTree } from "./src/BlockTree";
import { resolveMediaUrl, useComposClient } from "./src/client";
import { Composer } from "./src/Composer";
import { DraftEditor } from "./src/DraftEditor";
import { HtmlView } from "./src/HtmlView";
import { QrScannerModal } from "./src/QrScanner";
import { ConnectModal, MinibufferSheet, PickerSheet, TransientSheet } from "./src/Sheets";
import { FONTS, resolveTheme, styleForClass } from "./src/theme";
import type { SheetKind } from "./src/types";

function MainApp() {
  const client = useComposClient();
  const [connectOpen, setConnectOpen] = useState(false);
  const [qrOpen, setQrOpen] = useState(false);
  const [refreshing, setRefreshing] = useState(false);
  const scrollRef = useRef<any>(null);

  const theme = useMemo(() => resolveTheme(client.faces), [client.faces]);
  const st = client.state;
  const header = st?.header;
  const connected = client.status === "connected";

  const statusColor =
    client.status === "connected"
      ? theme.good
      : client.status === "connecting" || client.status === "reconnecting"
        ? theme.warn
        : theme.bad;

  const isAts = !!(header?.mode && header.mode.startsWith("ats-"));

  const handleRefresh = async () => {
    setRefreshing(true);
    client.sendKey("g");
    setTimeout(() => setRefreshing(false), 600);
  };

  const renderBody = () => {
    if (!st) {
      return (
        <View style={styles.emptyWrap}>
          <Text style={[styles.emptyTitle, { color: theme.fg }]}>
            {client.serverUrl ? "compos · connecting" : "compos"}
          </Text>
          <Text style={[styles.emptySub, { color: theme.dim }]}>
            {client.error || (client.serverUrl ? client.serverUrl : "Scan M-x pair or enter your daemon URL.")}
          </Text>
          <View style={styles.emptyActions}>
            <Pressable
              onPress={() => setQrOpen(true)}
              style={[styles.primaryBtn, { backgroundColor: theme.fg }]}
            >
              <Text style={[styles.primaryBtnText, { color: theme.bg }]}>
                {Platform.OS === "web" ? "PAIR URI" : "SCAN QR"}
              </Text>
            </Pressable>
            {client.serverUrl ? (
              <Pressable
                onPress={client.reconnect}
                style={[styles.secondaryBtn, { borderColor: theme.border, backgroundColor: theme.surface }]}
              >
                <Text style={[styles.primaryBtnText, { color: theme.fg }]}>RETRY</Text>
              </Pressable>
            ) : null}
            <Pressable
              onPress={() => setConnectOpen(true)}
              style={[styles.secondaryBtn, { borderColor: theme.border, backgroundColor: theme.surface }]}
            >
              <Text style={[styles.primaryBtnText, { color: theme.fg }]}>URL</Text>
            </Pressable>
          </View>
        </View>
      );
    }

    if (st.render_mode === "text" && !header?.read_only && typeof st.text === "string") {
      return (
        <DraftEditor
          buffer={header?.buffer || ""}
          mode={header?.mode || ""}
          initialText={st.text}
          theme={theme}
          onSave={(text, saveCmd) => client.saveDraftText(header?.buffer || "", text, saveCmd)}
          onAbort={() => {
            if (header?.mode === "ats-draft-mode") client.runCommand("ats-draft-abort");
            else client.goBack();
          }}
        />
      );
    }

    if (st.render_mode === "html" || st.render_mode === "markdown") {
      return <HtmlView html={st.preview || ""} style={{ flex: 1, backgroundColor: theme.bg }} />;
    }

    if (st.render_mode === "file") {
      const uri = resolveMediaUrl(client.serverUrl, st.file_url, client.token);
      if (!uri) {
        return (
          <View style={styles.emptyWrap}>
            <Text style={{ color: theme.dim, fontFamily: FONTS.mono, fontSize: 12 }}>No file URL</Text>
          </View>
        );
      }
      return <HtmlView uri={uri} style={{ flex: 1, backgroundColor: theme.bg }} />;
    }

    if (st.render_mode === "blocks") {
      return (
        <ScrollView
          ref={scrollRef}
          style={{ flex: 1 }}
          contentContainerStyle={styles.scrollContent}
          keyboardShouldPersistTaps="handled"
          onContentSizeChange={() => {
            if (header?.chat) {
              scrollRef.current?.scrollToEnd({ animated: false });
            }
          }}
          refreshControl={
            <RefreshControl
              refreshing={refreshing}
              onRefresh={handleRefresh}
              tintColor={theme.accent}
            />
          }
        >
          <BlockTree
            blocks={st.blocks || []}
            faces={client.faces}
            theme={theme}
            serverUrl={client.serverUrl}
            token={client.token}
            verbosity={header?.verbosity || "info"}
            onClick={client.sendBlockClick}
          />
        </ScrollView>
      );
    }

    return (
      <ScrollView style={{ flex: 1 }} contentContainerStyle={styles.scrollContent}>
        {(st.lines || []).map((ln) => (
          <Text key={ln.num} style={[styles.monoLine, { color: theme.fg }]} selectable>
            {ln.segs.length > 0
              ? ln.segs.map(([txt, cls], i) => (
                  <Text key={i} style={styleForClass(cls, client.faces, theme)}>
                    {txt}
                  </Text>
                ))
              : " "}
          </Text>
        ))}
      </ScrollView>
    );
  };

  const navItems: Array<{ to: SheetKind | "mx"; label: string }> = [
    { to: "chats", label: "CHATS" },
    { to: "apps", label: "APPS" },
    { to: "buffers", label: "BUFFERS" },
    { to: "groups", label: "GROUPS" },
    { to: "mx", label: "M-X" },
  ];

  const showConnect = connectOpen || (client.urlLoaded && !client.serverUrl);

  const shell = (
    <SafeAreaView
      style={[
        styles.container,
        { backgroundColor: theme.bg },
        Platform.OS === "web" && [styles.webFrame, { borderColor: theme.border }],
      ]}
      edges={["top", "bottom"]}
    >
      <StatusBar style={theme.isDark ? "light" : "dark"} />

      {/* Editorial header matching mobile.css .hh-head */}
      <View style={[styles.headerBar, { borderBottomColor: theme.border, backgroundColor: theme.surface }]}>
        {header?.detail ? (
          <Pressable onPress={client.closeDetail} style={styles.backBtn}>
            <Text style={[styles.backText, { color: theme.accent }]}>BACK</Text>
          </Pressable>
        ) : null}

        <View style={{ flex: 1, minWidth: 0 }}>
          {header?.group || header?.llm ? (
            <View style={styles.headerTopRow}>
              {header.group ? (
                <Text style={[styles.headerGroup, { color: theme.accent }]} numberOfLines={1}>
                  {header.group}
                </Text>
              ) : null}
              {header.llm ? (
                <Text style={[styles.headerLlm, { color: theme.dim }]} numberOfLines={1}>
                  {header.llm}
                </Text>
              ) : null}
            </View>
          ) : null}
          <Text style={[styles.headerTitle, { color: theme.fg }]} numberOfLines={1}>
            {header?.title || st?.name || "compos"}
          </Text>
        </View>

        {isAts ? (
          <Pressable
            onPress={() => client.runCommand("ats-palette")}
            style={[styles.headActionBtn, { borderColor: theme.border }]}
          >
            <Text style={[styles.headActionText, { color: theme.accent }]}>FIND</Text>
          </Pressable>
        ) : null}

        {header?.chat ? (
          <Pressable onPress={client.toggleStar} style={styles.starBtn}>
            <Text style={{ color: header.starred ? theme.warn : theme.dim, fontSize: 18 }}>
              {header.starred ? "★" : "☆"}
            </Text>
          </Pressable>
        ) : null}

        <Pressable onPress={() => setConnectOpen(true)} style={styles.statusBtn}>
          <View style={[styles.statusDot, { backgroundColor: statusColor }]} />
        </Pressable>
      </View>

      {/* Reconnecting pill (never wipes state) */}
      {client.status !== "connected" && st ? (
        <Pressable
          onPress={client.reconnect}
          style={[styles.offlineBanner, { backgroundColor: theme.fg }]}
        >
          <Text style={[styles.offlineText, { color: theme.bg }]}>
            {client.status === "reconnecting" ? "RECONNECTING... (TAP TO RETRY)" : "OFFLINE (TAP TO RECONNECT)"}
          </Text>
        </Pressable>
      ) : null}

      {/* Chat verbosity bar (summary / info / log) */}
      {header?.chat ? (
        <View style={[styles.verbBar, { borderBottomColor: theme.ruleSoft, backgroundColor: theme.surface }]}>
          {(["summary", "info", "log"] as const).map((lvl) => {
            const on = (header.verbosity || "info") === lvl;
            return (
              <Pressable
                key={lvl}
                onPress={() => client.runCommand(`agent-verbosity-${lvl}`)}
                style={[styles.verbTab, { borderBottomColor: on ? theme.accent : "transparent" }]}
              >
                <Text style={[styles.verbText, { color: on ? theme.fg : theme.dim, fontWeight: on ? "600" : "500" }]}>
                  {lvl.toUpperCase()}
                </Text>
              </Pressable>
            );
          })}
        </View>
      ) : null}

      {/* Header tabs (ATS sections, status/fit filters, detail sub-tabs) */}
      {st && st.header_blocks && st.header_blocks.length > 0 ? (
        <View style={[styles.subBar, { borderBottomColor: theme.border, backgroundColor: theme.surface }]}>
          <BlockTree
            blocks={st.header_blocks}
            faces={client.faces}
            theme={theme}
            serverUrl={client.serverUrl}
            token={client.token}
            onClick={client.sendBlockClick}
            compact
          />
        </View>
      ) : null}

      {/* Body + Footer + Composer + Inline PickerSheet (stays above bottom nav bar) */}
      <View style={{ flex: 1, position: "relative" }}>
      <KeyboardAvoidingView
        style={{ flex: 1 }}
        behavior={Platform.OS === "ios" ? "padding" : undefined}
        keyboardVerticalOffset={Platform.OS === "ios" ? 54 : 0}
      >
        <View style={{ flex: 1 }}>{renderBody()}</View>

        {st && st.footer_blocks && st.footer_blocks.length > 0 && !header?.chat ? (
          <ScrollView
            horizontal
            showsHorizontalScrollIndicator={false}
            style={[styles.footerBar, { borderTopColor: theme.border, backgroundColor: theme.surface }]}
            contentContainerStyle={styles.footerContent}
          >
            <BlockTree
              blocks={st.footer_blocks}
              faces={client.faces}
              theme={theme}
              serverUrl={client.serverUrl}
              token={client.token}
              onClick={client.sendBlockClick}
              compact
            />
          </ScrollView>
        ) : null}

        {st?.echo ? (
          <View style={[styles.echoBar, { borderTopColor: theme.ruleSoft, backgroundColor: theme.surface }]}>
            <Text style={[styles.echoText, { color: theme.dim }]} numberOfLines={1}>
              {st.echo}
            </Text>
          </View>
        ) : null}

        {header?.chat && header.buffer ? (
          <Composer
            buffer={header.buffer}
            connected={connected}
            theme={theme}
            onSend={client.compose}
            onSteer={client.steer}
          />
        ) : null}
      </KeyboardAvoidingView>

      <PickerSheet
        sheet={client.sheet}
        filter={client.sheetFilter}
        sections={client.sheetSections}
        loading={client.sheetLoading}
        theme={theme}
        onFilter={client.filterSheet}
        onPick={client.pickSheetRow}
        onClose={client.closeSheet}
        onCloseChat={client.closeChat}
        onNav={client.nav}
      />
      </View>

      {/* Bottom 5-tab bar matching mobile.css .hh-nav */}
      <View style={[styles.navBar, { borderTopColor: theme.border, backgroundColor: theme.panelDim }]}>
        {navItems.map((item) => {
          const active =
            item.to === "chats"
              ? client.sheet === "chats" || (!client.sheet && !!header?.chat)
              : client.sheet === item.to;
          return (
            <Pressable
              key={item.to}
              onPress={() => {
                if (item.to === "mx") client.nav("mx");
                else if (client.sheet === item.to) client.closeSheet();
                else client.openSheet(item.to);
              }}
              style={[
                styles.navBtn,
                active && { backgroundColor: theme.bg },
              ]}
            >
              <Text
                style={[
                  styles.navLabel,
                  { color: active ? theme.accent : theme.dim, fontWeight: active ? "600" : "500" },
                ]}
              >
                {item.label}
              </Text>
            </Pressable>
          );
        })}
      </View>

      {/* Modal prompts */}
      <MinibufferSheet
        mb={st?.minibuffer || null}
        theme={theme}
        onKey={client.sendKey}
        onKeys={client.sendKeys}
        onPick={client.pickCandidate}
        onTab={client.pickMbTab}
      />

      <TransientSheet
        transient={!st?.minibuffer ? st?.transient || null : null}
        theme={theme}
        onPick={client.pickTransient}
        onCancel={() => client.sendKey("C-g")}
      />

      <ConnectModal
        visible={showConnect && !qrOpen}
        serverUrl={client.serverUrl}
        status={client.status}
        error={client.error}
        theme={theme}
        onSave={async (u) => {
          await client.setServerUrl(u);
          setConnectOpen(false);
        }}
        onScanQr={() => {
          setConnectOpen(false);
          setQrOpen(true);
        }}
        onClose={client.serverUrl ? () => setConnectOpen(false) : undefined}
      />

      <QrScannerModal
        visible={qrOpen}
        theme={theme}
        onClose={() => setQrOpen(false)}
        onScanned={async (data) => {
          setQrOpen(false);
          await client.pairFromQr(data);
        }}
      />
    </SafeAreaView>
  );

  if (Platform.OS === "web") {
    return (
      <View style={[styles.webBackdrop, { backgroundColor: theme.panelDim }]}>
        {shell}
      </View>
    );
  }
  return shell;
}

export default function App() {
  return (
    <SafeAreaProvider>
      <MainApp />
    </SafeAreaProvider>
  );
}

const styles = StyleSheet.create({
  webBackdrop: {
    flex: 1,
    alignItems: "center",
    justifyContent: "center",
  },
  webFrame: {
    width: "100%",
    maxWidth: 460,
    borderLeftWidth: 1,
    borderRightWidth: 1,
  },
  container: { flex: 1 },
  headerBar: {
    flexDirection: "row",
    alignItems: "center",
    gap: 8,
    minHeight: 52,
    paddingHorizontal: 14,
    paddingVertical: 8,
    borderBottomWidth: StyleSheet.hairlineWidth,
  },
  headerTopRow: { flexDirection: "row", alignItems: "baseline", gap: 10 },
  headerGroup: {
    fontFamily: FONTS.mono,
    fontSize: 10,
    letterSpacing: 1.5,
    textTransform: "uppercase",
    fontWeight: "600",
  },
  headerLlm: { fontFamily: FONTS.mono, fontSize: 11, flexShrink: 1 },
  headerTitle: { fontFamily: FONTS.serif, fontSize: 18, lineHeight: 22 },
  backBtn: { paddingRight: 4, paddingVertical: 6 },
  backText: { fontFamily: FONTS.mono, fontSize: 11, letterSpacing: 1, fontWeight: "600" },
  headActionBtn: { paddingHorizontal: 8, paddingVertical: 4, borderWidth: StyleSheet.hairlineWidth },
  headActionText: { fontFamily: FONTS.mono, fontSize: 10, letterSpacing: 1, fontWeight: "600" },
  starBtn: { paddingHorizontal: 6, paddingVertical: 4 },
  statusBtn: { padding: 8 },
  statusDot: { width: 8, height: 8, borderRadius: 4 },
  offlineBanner: {
    paddingHorizontal: 12,
    paddingVertical: 5,
    alignItems: "center",
  },
  offlineText: { fontFamily: FONTS.mono, fontSize: 10, letterSpacing: 1 },
  verbBar: {
    flexDirection: "row",
    paddingHorizontal: 14,
    gap: 18,
    borderBottomWidth: StyleSheet.hairlineWidth,
  },
  verbTab: {
    paddingVertical: 7,
    borderBottomWidth: 2,
  },
  verbText: {
    fontFamily: FONTS.mono,
    fontSize: 10,
    letterSpacing: 1.1,
  },
  subBar: {
    paddingHorizontal: 10,
    borderBottomWidth: StyleSheet.hairlineWidth,
  },
  scrollContent: { paddingHorizontal: 14, paddingTop: 12, paddingBottom: 24 },
  monoLine: { fontFamily: FONTS.mono, fontSize: 13, lineHeight: 19.5 },
  footerBar: {
    maxHeight: 50,
    borderTopWidth: StyleSheet.hairlineWidth,
  },
  footerContent: { paddingHorizontal: 12, paddingVertical: 6, alignItems: "center" },
  echoBar: {
    paddingHorizontal: 14,
    paddingVertical: 5,
    borderTopWidth: StyleSheet.hairlineWidth,
  },
  echoText: { fontFamily: FONTS.mono, fontSize: 11 },
  navBar: {
    flexDirection: "row",
    borderTopWidth: StyleSheet.hairlineWidth,
    minHeight: 50,
  },
  navBtn: { flex: 1, alignItems: "center", justifyContent: "center", paddingVertical: 12 },
  navLabel: { fontFamily: FONTS.mono, fontSize: 10, letterSpacing: 0.9 },
  emptyWrap: { flex: 1, alignItems: "center", justifyContent: "center", padding: 28, gap: 10 },
  emptyTitle: { fontFamily: FONTS.serif, fontSize: 22 },
  emptySub: { fontFamily: FONTS.mono, fontSize: 12, textAlign: "center" },
  emptyActions: { flexDirection: "row", flexWrap: "wrap", justifyContent: "center", gap: 10, marginTop: 10 },
  primaryBtn: { paddingHorizontal: 16, paddingVertical: 10 },
  secondaryBtn: { paddingHorizontal: 14, paddingVertical: 10, borderWidth: 1 },
  primaryBtnText: { fontFamily: FONTS.mono, fontSize: 11, letterSpacing: 1.1, fontWeight: "600" },
});
