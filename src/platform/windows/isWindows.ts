import { Platform } from 'react-native';

export const IS_WINDOWS = Platform.OS === 'windows';
export const IS_MACOS = Platform.OS === 'macos';
export const IS_DESKTOP = IS_WINDOWS || IS_MACOS;
