module.exports = {
  dependencies: {
    'react-native-brightness-newarch': {
      platforms: {
        android: null,
        windows: null,
        macos: null,
      },
    },
    'react-native-vector-icons': {
      platforms: {
        ios: null, // disable auto-linking for iOS if not needed
        macos: null,
      },
    },
    'react-native-webview': {
      platforms: { windows: null },
    },
    '@react-native-community/slider': {
      platforms: { windows: null, macos: null },
    },
    'react-native-screens': {
      platforms: { windows: null, macos: null },
    },
    '@react-native-picker/picker': {
      platforms: { windows: null, macos: null },
    },
    'react-native-safe-area-context': {
      platforms: { windows: null, macos: null },
    },
    'react-native-vision-camera': {
      platforms: { windows: null, macos: null },
    },
    'react-native-fs': {
      platforms: { windows: null, macos: null },
    },
    '@react-native-cookies/cookies': {
      platforms: { windows: null, macos: null },
    },
    'react-native-gesture-handler': {
      platforms: { windows: null, macos: null },
    },
    'react-native-keychain': {
      platforms: { windows: null, macos: null },
    },
    '@react-native-async-storage/async-storage': {
      platforms: { windows: null, macos: null },
    },
    'react-native-webview-windows': {
      platforms: { android: null, ios: null, macos: null },
    },
  },
  assets: ['./node_modules/react-native-vector-icons/Fonts'],
};
