import React, { useState } from "react";
import { Modal, Pressable, StyleSheet, Text, TextInput, View } from "react-native";
import type { AppTheme } from "./theme";

export const QrScannerModal: React.FC<{
  visible: boolean;
  theme: AppTheme;
  onScanned: (data: string) => void;
  onClose: () => void;
}> = ({ visible, theme, onScanned, onClose }) => {
  const [uri, setUri] = useState("");
  if (!visible) return null;

  return (
    <Modal visible animationType="fade" transparent onRequestClose={onClose}>
      <View style={styles.scrim}>
        <View style={[styles.card, { backgroundColor: theme.bg, borderColor: theme.border }]}>
          <Text style={[styles.title, { color: theme.fg }]}>Paste M-x pair URI</Text>
          <Text style={{ color: theme.dim, fontSize: 13, marginTop: 4 }}>
            Paste the compos://pair?... line from *pair* in compos.
          </Text>
          <TextInput
            value={uri}
            onChangeText={setUri}
            placeholder="compos://pair?u=...&t=..."
            placeholderTextColor={theme.dim}
            autoCapitalize="none"
            autoCorrect={false}
            style={[styles.input, { color: theme.fg, backgroundColor: theme.surface, borderColor: theme.border }]}
          />
          <View style={styles.row}>
            <Pressable onPress={onClose} style={[styles.btn, { borderColor: theme.border }]}>
              <Text style={{ color: theme.dim, fontWeight: "600" }}>Cancel</Text>
            </Pressable>
            <Pressable
              onPress={() => {
                if (uri.trim()) onScanned(uri.trim());
              }}
              style={[styles.okBtn, { backgroundColor: theme.accent }]}
            >
              <Text style={{ color: "#fff", fontWeight: "700" }}>Pair</Text>
            </Pressable>
          </View>
        </View>
      </View>
    </Modal>
  );
};

const styles = StyleSheet.create({
  scrim: { flex: 1, backgroundColor: "rgba(0,0,0,0.45)", justifyContent: "center", padding: 20 },
  card: { borderRadius: 16, borderWidth: 1, padding: 18 },
  title: { fontSize: 17, fontWeight: "700" },
  input: {
    height: 40,
    borderRadius: 10,
    borderWidth: 1,
    paddingHorizontal: 12,
    fontSize: 14,
    marginTop: 12,
  },
  row: { flexDirection: "row", justifyContent: "flex-end", gap: 10, marginTop: 16 },
  btn: { paddingHorizontal: 12, paddingVertical: 9, borderRadius: 8, borderWidth: 1 },
  okBtn: { paddingHorizontal: 16, paddingVertical: 10, borderRadius: 10 },
});
