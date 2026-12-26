import React, { useEffect, useState } from "react";
import { Pressable, StyleSheet, Text, TextInput, View } from "react-native";
import type { AppTheme } from "./theme";

export const DraftEditor: React.FC<{
  buffer: string;
  mode: string;
  initialText: string;
  theme: AppTheme;
  onSave: (text: string, saveCmd?: string) => Promise<boolean>;
  onAbort: () => void;
}> = ({ buffer, mode, initialText, theme, onSave, onAbort }) => {
  const [text, setText] = useState(initialText);
  const [saving, setSaving] = useState(false);

  useEffect(() => {
    setText(initialText);
  }, [buffer, initialText]);

  const isAtsDraft = mode === "ats-draft-mode";

  const handleSave = async () => {
    setSaving(true);
    await onSave(text, isAtsDraft ? "ats-draft-save" : "save-buffer");
    setSaving(false);
  };

  return (
    <View style={[styles.wrap, { backgroundColor: theme.bg }]}>
      <View style={[styles.bar, { borderBottomColor: theme.border, backgroundColor: theme.surface }]}>
        <Pressable onPress={onAbort} style={[styles.btn, { borderColor: theme.bad }]}>
          <Text style={{ color: theme.bad, fontWeight: "600" }}>{isAtsDraft ? "Discard" : "Cancel"}</Text>
        </Pressable>
        <Text style={{ color: theme.dim, fontSize: 13, flex: 1, textAlign: "center" }} numberOfLines={1}>
          {isAtsDraft ? "Editing ATS draft" : mode || "Editable buffer"}
        </Text>
        <Pressable
          onPress={handleSave}
          disabled={saving}
          style={[styles.btn, { backgroundColor: theme.good, borderColor: theme.good, opacity: saving ? 0.6 : 1 }]}
        >
          <Text style={{ color: "#fff", fontWeight: "700" }}>{saving ? "Saving..." : "Save"}</Text>
        </Pressable>
      </View>
      <TextInput
        value={text}
        onChangeText={setText}
        multiline
        textAlignVertical="top"
        style={[styles.input, { color: theme.fg, backgroundColor: theme.bg }]}
      />
    </View>
  );
};

const styles = StyleSheet.create({
  wrap: { flex: 1 },
  bar: {
    flexDirection: "row",
    alignItems: "center",
    gap: 10,
    paddingHorizontal: 12,
    paddingVertical: 8,
    borderBottomWidth: StyleSheet.hairlineWidth,
  },
  btn: { paddingHorizontal: 12, paddingVertical: 6, borderRadius: 8, borderWidth: 1 },
  input: { flex: 1, padding: 14, fontSize: 15, lineHeight: 22 },
});
