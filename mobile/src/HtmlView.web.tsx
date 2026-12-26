import React from "react";
import { View, type StyleProp, type ViewStyle } from "react-native";

export const HtmlView: React.FC<{
  html?: string;
  uri?: string;
  style?: StyleProp<ViewStyle>;
  nestedScrollEnabled?: boolean;
}> = ({ html, uri, style }) => {
  return (
    <View style={[{ overflow: "hidden" }, style]}>
      <iframe
        src={uri || undefined}
        srcDoc={uri ? undefined : html || ""}
        sandbox="allow-same-origin allow-scripts"
        style={{ width: "100%", height: "100%", border: "none" }}
        title="compos preview"
      />
    </View>
  );
};
