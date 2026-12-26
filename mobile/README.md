# compos mobile (Expo)

Native Android and iOS client for compos. Connects to the daemon JSON WebSocket at `/client` over loopback or Tailscale.

## Run on your phone with Expo Go

```sh
cd mobile
npm install
npx expo start --tunnel
```

Scan the QR code in Expo Go (Android or iOS), then enter your compos daemon Tailscale URL (for example `https://your-mac.tailnet.ts.net` or `http://100.x.y.z:4004`).

## Build a shareable Android APK

```sh
cd mobile
npx eas-cli build --platform android --profile preview
```
