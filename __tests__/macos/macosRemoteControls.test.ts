/**
 * Tests for macOS remote control dispatch in deviceCommands.ts.
 */

const mockSetVolume = jest.fn();
const mockPlayBeep = jest.fn();
const mockSpeakText = jest.fn();
const mockStopAudio = jest.fn();
const mockSetBrightness = jest.fn();
const mockShowToast = jest.fn();
const mockTurnScreenOn = jest.fn();
const mockTurnScreenOff = jest.fn();
const mockLockScreen = jest.fn();
const mockRestartApp = jest.fn();
const mockReboot = jest.fn();
const mockClearWebViewCache = jest.fn();
const mockSetKioskMode = jest.fn();
const mockBringToFront = jest.fn();
const mockLaunchExternalApp = jest.fn();
const mockEmit = jest.fn();

jest.mock('react-native', () => ({
  Platform: { OS: 'macos' },
  NativeModules: {
    InputInjectionModule: {
      sendKey: jest.fn(),
      sendText: jest.fn(),
      tap: jest.fn(),
      swipe: jest.fn(),
    },
    ScreenshotModule: {
      getScreenInfo: jest.fn(async () =>
        JSON.stringify({ screenWidth: 1920, screenHeight: 1080, frameWidth: 1080, frameHeight: 608 })
      ),
    },
    PackageInstallModule: { listPackages: jest.fn(async () => '[]') },
    AudioControlModule: {
      setVolume: (...args: unknown[]) => mockSetVolume(...args),
      playBeep: (...args: unknown[]) => mockPlayBeep(...args),
      speakText: (...args: unknown[]) => mockSpeakText(...args),
      stopAudio: (...args: unknown[]) => mockStopAudio(...args),
    },
    KioskModule: {
      setBrightness: (...args: unknown[]) => mockSetBrightness(...args),
      showToast: (...args: unknown[]) => mockShowToast(...args),
      turnScreenOn: (...args: unknown[]) => mockTurnScreenOn(...args),
      turnScreenOff: (...args: unknown[]) => mockTurnScreenOff(...args),
      lockScreen: (...args: unknown[]) => mockLockScreen(...args),
      restartApp: (...args: unknown[]) => mockRestartApp(...args),
      reboot: (...args: unknown[]) => mockReboot(...args),
      clearWebViewCache: (...args: unknown[]) => mockClearWebViewCache(...args),
      setKioskMode: (...args: unknown[]) => mockSetKioskMode(...args),
      bringToFront: (...args: unknown[]) => mockBringToFront(...args),
    },
    AppLauncherModule: {
      launchExternalApp: (...args: unknown[]) => mockLaunchExternalApp(...args),
    },
  },
  DeviceEventEmitter: { emit: (...args: unknown[]) => mockEmit(...args), addListener: jest.fn() },
}));

jest.mock('../../src/platform/windows/apps/msixInstaller', () => ({
  installMsix: jest.fn(),
  uninstallMsix: jest.fn(),
}));

jest.mock('../../src/platform/macos/apps/macosInstaller', () => ({
  installMacPackage: jest.fn(),
  uninstallMacPackage: jest.fn(),
}));

import { dispatchDeviceCommand } from '../../src/platform/windows/commands/deviceCommands';

describe('macOS remote control commands', () => {
  beforeEach(() => {
    jest.clearAllMocks();
    mockSetVolume.mockResolvedValue(undefined);
    mockPlayBeep.mockResolvedValue(true);
    mockSpeakText.mockResolvedValue(true);
    mockStopAudio.mockResolvedValue(true);
    mockSetBrightness.mockResolvedValue(65);
    mockShowToast.mockResolvedValue(true);
    mockTurnScreenOn.mockResolvedValue(true);
    mockTurnScreenOff.mockResolvedValue(true);
    mockLockScreen.mockResolvedValue(true);
    mockRestartApp.mockResolvedValue(true);
    mockReboot.mockResolvedValue(true);
    mockClearWebViewCache.mockResolvedValue(true);
    mockSetKioskMode.mockResolvedValue(undefined);
    mockBringToFront.mockResolvedValue(true);
    mockLaunchExternalApp.mockResolvedValue(true);
  });

  it('setVolume clamps 0..100, invokes AudioControlModule, and syncs onApiCommand', async () => {
    const res = await dispatchDeviceCommand('setVolume', { value: 120 });
    expect(mockSetVolume).toHaveBeenCalledWith(100);
    expect(mockEmit).toHaveBeenCalledWith('onApiCommand', {
      command: 'setVolume',
      params: JSON.stringify({ value: 100 }),
    });
    expect(res).toEqual({ executed: true, success: true, command: 'setVolume', volume: 100 });
  });

  it('setBrightness invokes KioskModule.setBrightness and propagates unsupported display error', async () => {
    const ok = await dispatchDeviceCommand('setBrightness', { value: 65 });
    expect(mockSetBrightness).toHaveBeenCalledWith(65);
    expect(mockEmit).toHaveBeenCalledWith('onApiCommand', {
      command: 'setBrightness',
      params: JSON.stringify({ value: 65 }),
    });
    expect(ok).toEqual({ executed: true, success: true, command: 'setBrightness', brightness: 65 });

    mockSetBrightness.mockRejectedValueOnce(new Error('No brightness-controllable display found'));
    const fail = await dispatchDeviceCommand('setBrightness', { value: 40 });
    expect(fail.executed).toBe(false);
    expect(fail.error).toContain('No brightness-controllable display found');
  });

  it('tts validates non-empty text and invokes speakText', async () => {
    const empty = await dispatchDeviceCommand('tts', { text: '   ' });
    expect(empty.executed).toBe(false);
    expect(mockSpeakText).not.toHaveBeenCalled();

    const ok = await dispatchDeviceCommand('tts', { text: 'Hello Mac', language: 'en-US' });
    expect(mockSpeakText).toHaveBeenCalledWith('Hello Mac', 'en-US');
    expect(ok.executed).toBe(true);
  });

  it('toast validates text and invokes showToast with clamped duration', async () => {
    const empty = await dispatchDeviceCommand('toast', { text: '' });
    expect(empty.executed).toBe(false);

    const ok = await dispatchDeviceCommand('toast', { text: 'Hi', duration: 99999 });
    expect(mockShowToast).toHaveBeenCalledWith('Hi', 15000);
    expect(ok.executed).toBe(true);
  });

  it('audioBeep and audioStop call AudioControlModule directly', async () => {
    expect((await dispatchDeviceCommand('audioBeep', {})).executed).toBe(true);
    expect(mockPlayBeep).toHaveBeenCalledTimes(1);

    expect((await dispatchDeviceCommand('audioStop', {})).executed).toBe(true);
    expect(mockStopAudio).toHaveBeenCalledTimes(1);
  });

  it('screenOn, screenOff, and wake invoke KioskModule display power and emit event', async () => {
    expect((await dispatchDeviceCommand('screenOn', {})).executed).toBe(true);
    expect((await dispatchDeviceCommand('wake', {})).executed).toBe(true);
    expect(mockTurnScreenOn).toHaveBeenCalledTimes(2);

    expect((await dispatchDeviceCommand('screenOff', {})).executed).toBe(true);
    expect(mockTurnScreenOff).toHaveBeenCalledTimes(1);
  });

  it('lockDevice and restartUi call native KioskModule methods', async () => {
    expect((await dispatchDeviceCommand('lockDevice', {})).executed).toBe(true);
    expect(mockLockScreen).toHaveBeenCalledTimes(1);

    expect((await dispatchDeviceCommand('restartUi', {})).executed).toBe(true);
    expect(mockRestartApp).toHaveBeenCalledTimes(1);
  });

  it('reboot calls KioskModule.reboot and propagates permission failure', async () => {
    expect((await dispatchDeviceCommand('reboot', {})).executed).toBe(true);
    expect(mockReboot).toHaveBeenCalledTimes(1);

    mockReboot.mockRejectedValueOnce(new Error('Automation permission denied'));
    const fail = await dispatchDeviceCommand('reboot', {});
    expect(fail.executed).toBe(false);
    expect(fail.error).toContain('Automation permission denied');
  });

  it('clearCache clears native WKWebsiteDataStore and emits onApiCommand', async () => {
    expect((await dispatchDeviceCommand('clearCache', {})).executed).toBe(true);
    expect(mockClearWebViewCache).toHaveBeenCalledTimes(1);
    expect(mockEmit).toHaveBeenCalledWith('onApiCommand', {
      command: 'clearCache',
      params: '{}',
    });
  });

  it('kioskMode and bringToFront call KioskModule and sync state', async () => {
    const kiosk = await dispatchDeviceCommand('kioskMode', { enabled: true });
    expect(mockSetKioskMode).toHaveBeenCalledWith(true);
    expect(mockEmit).toHaveBeenCalledWith('onApiCommand', {
      command: 'kioskMode',
      params: JSON.stringify({ enabled: true }),
    });
    expect(kiosk).toEqual({ executed: true, success: true, command: 'kioskMode', enabled: true });

    const front = await dispatchDeviceCommand('bringToFront', {});
    expect(mockBringToFront).toHaveBeenCalledTimes(1);
    expect(front.executed).toBe(true);
  });

  it('launchApp validates package and invokes AppLauncherModule', async () => {
    expect((await dispatchDeviceCommand('launchApp', {})).executed).toBe(false);
    const ok = await dispatchDeviceCommand('launchApp', { package: 'com.apple.calculator' });
    expect(mockLaunchExternalApp).toHaveBeenCalledWith('com.apple.calculator');
    expect(ok).toEqual({
      executed: true,
      success: true,
      command: 'launchApp',
      package: 'com.apple.calculator',
    });
  });
});
