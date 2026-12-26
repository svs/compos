import React from "react";
import type { StyleProp, ViewStyle } from "react-native";
import { WebView } from "react-native-webview";

export const HtmlView: React.FC<{
  html?: string;
  uri?: string;
  style?: StyleProp<ViewStyle>;
  nestedScrollEnabled?: boolean;
}> = ({ html, uri, style, nestedScrollEnabled }) => {
  const source = uri ? { uri } : { html: html || "" };
  return (
    <WebView
      originWhitelist={["*"]}
      source={source}
      style={style}
      nestedScrollEnabled={nestedScrollEnabled}
    />
  );
};
