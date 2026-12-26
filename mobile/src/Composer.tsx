import React, { useEffect, useRef, useState } from "react";
import { Platform, Pressable, StyleSheet, Text, TextInput, View } from "react-native";
import AsyncStorage from "@react-native-async-storage/async-storage";
import { AppTheme, FONTS } from "./theme";

const DRAFT_PREFIX = "compos-mobile-draft:";

export const Composer: React.FC<{
  buffer: string;
  connected: boolean;
  theme: AppTheme;
  onSend: (text: string) => Promise<boolean>;
  onSteer: () => Promise<boolean>;
}> = ({ buffer, connected, theme, onSend, onSteer }) => {
  const [text, setText] = useState("");
  const lastSendTap = useRef(0);

  useEffect(() => {
    let active = true;
    AsyncStorage.getItem(DRAFT_PREFIX + buffer)
      .then((saved) => {
        if (active) setText(saved || "");
      })
      .catch(() => {});
    return () => { active = false; };
  }, [buffer]);

  const updateText = (val: string) => {
    setText(val);
    if (val) AsyncStorage.setItem(DRAFT_PREFIX + buffer, val).catch(() => {});
    else AsyncStorage.removeItem(DRAFT_PREFIX + buffer).catch(() => {});
  };

  const handlePress = async () => {
    const trimmed = text.trim();
    const now = Date.now();
    if (!trimmed) {
      if (now - lastSendTap.current < 900 && connected) {
        lastSendTap.current = 0;
        await onSteer();
      }
      return;
    }
    if (!connected) return;
    lastSendTap.current = now;
    const toSend = text;
    updateText("");
    const ok = await onSend(toSend);
    if (!ok) updateText(toSend);
  };

  const armed = !!text.trim() && connected;

  return (
    <View style={[styles.wrap, { borderTopColor: theme.border, backgroundColor: theme.surface }]}>
      <TextInput
        value={text}
        onChangeText={updateText}
        placeholder={connected ? "Message" : "Reconnecting..."}
        placeholderTextColor={theme.dim}
        multiline
        returnKeyType="send"
        enterKeyHint="send"
        submitBehavior="submit"
        enablesReturnKeyAutomatically
        onSubmitEditing={handlePress}
        onKeyPress={(e: any) => {
          if (Platform.OS === "web" && e.nativeEvent?.key === "Enter" && !e.nativeEvent?.shiftKey) {
            e.preventDefault?.();
            handlePress();
          }
        }}
        style={[styles.input, { color: theme.fg }]}
      />
      <Pressable
        onPress={handlePress}
        style={[
          styles.sendBtn,
          { backgroundColor: armed ? theme.fg : theme.panelDim },
        ]}
      >
        <Text
          style={[
            styles.sendText,
            { color: armed ? theme.bg : theme.dim },
          ]}
        >
          SEND
        </Text>
      </Pressable>
    </View>
  );
};

const styles = StyleSheet.create({
  wrap: {
    flexDirection: "row",
    alignItems: "flex-end",
    gap: 8,
    paddingHorizontal: 12,
    paddingVertical: 8,
    borderTopWidth: StyleSheet.hairlineWidth,
  },
  input: {
    flex: 1,
    maxHeight: 130,
    minHeight: 36,
    fontFamily: FONTS.mono,
    fontSize: 15,
    lineHeight: 21,
    paddingVertical: 6,
  },
  sendBtn: {
    paddingHorizontal: 14,
    paddingVertical: 9,
  },
  sendText: {
    fontFamily: FONTS.mono,
    fontSize: 11,
    letterSpacing: 1.1,
    fontWeight: "600",
  },
});
