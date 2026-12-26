import React, { useEffect, useRef } from "react";
import { Modal, Pressable, StyleSheet, Text, View } from "react-native";
import { CameraView, useCameraPermissions } from "expo-camera";
import type { AppTheme } from "./theme";

export const QrScannerModal: React.FC<{
  visible: boolean;
  theme: AppTheme;
  onScanned: (data: string) => void;
  onClose: () => void;
}> = ({ visible, theme, onScanned, onClose }) => {
  const [permission, requestPermission] = useCameraPermissions();
  const lockedRef = useRef(false);

  useEffect(() => {
    if (visible) {
      lockedRef.current = false;
      if (!permission?.granted) requestPermission();
    }
  }, [visible]);

  if (!visible) return null;

  return (
    <Modal visible animationType="slide" onRequestClose={onClose}>
      <View style={{ flex: 1, backgroundColor: "#000" }}>
        <View style={[styles.head, { backgroundColor: theme.surface, borderBottomColor: theme.border }]}>
          <Text style={[styles.title, { color: theme.fg }]}>Scan M-x pair QR</Text>
          <Pressable onPress={onClose} style={styles.closeBtn}>
            <Text style={{ color: theme.accent, fontWeight: "700" }}>Cancel</Text>
          </Pressable>
        </View>
        {permission?.granted ? (
          <CameraView
            style={{ flex: 1 }}
            facing="back"
            barcodeScannerSettings={{ barcodeTypes: ["qr"] }}
            onBarcodeScanned={({ data }) => {
              if (lockedRef.current || !data) return;
              console.log("[compos] qr scanned ->", String(data).slice(0, 60));
              lockedRef.current = true;
              onScanned(data);
            }}
          />
        ) : (
          <View style={styles.permWrap}>
            <Text style={{ color: "#fff", textAlign: "center", fontSize: 15 }}>
              Camera permission is needed to scan the M-x pair QR code.
            </Text>
            <Pressable onPress={requestPermission} style={[styles.okBtn, { backgroundColor: theme.accent }]}>
              <Text style={{ color: "#fff", fontWeight: "700" }}>Allow camera</Text>
            </Pressable>
          </View>
        )}
      </View>
    </Modal>
  );
};

const styles = StyleSheet.create({
  head: {
    flexDirection: "row",
    alignItems: "center",
    justifyContent: "space-between",
    paddingHorizontal: 16,
    paddingVertical: 12,
    paddingTop: 52,
    borderBottomWidth: StyleSheet.hairlineWidth,
  },
  title: { fontSize: 17, fontWeight: "700" },
  closeBtn: { paddingHorizontal: 6, paddingVertical: 4 },
  permWrap: { flex: 1, alignItems: "center", justifyContent: "center", padding: 24, gap: 12 },
  okBtn: { paddingHorizontal: 16, paddingVertical: 10, borderRadius: 10 },
});
