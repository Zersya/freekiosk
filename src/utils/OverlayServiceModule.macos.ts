import { DeviceEventEmitter, NativeEventEmitter, NativeModules } from 'react-native';

interface OverlayServiceModuleType {
  startOverlayService(
    tapCount: number,
    tapTimeout: number,
    returnMode: string,
    buttonPosition: string,
    lockedPackage?: string | null,
    autoRelaunch?: boolean,
    nfcEnabled?: boolean
  ): Promise<boolean>;
  updateInactivityConfig(delayMs: number, enabled: boolean): Promise<boolean>;
  stopOverlayService(): Promise<boolean>;
  setButtonOpacity(opacity: number): Promise<boolean>;
  getButtonOpacity(): Promise<number>;
  setStatusBarEnabled(enabled: boolean): Promise<boolean>;
  getStatusBarEnabled(): Promise<boolean>;
  setTestMode(enabled: boolean): Promise<boolean>;
  setBackButtonMode(mode: string): Promise<boolean>;
}

const { OverlayServiceModule: NativeOverlay } = NativeModules;

// Register no-op listeners so RCTEventEmitter calls startObserving().
// Native events already dispatch via the global RCTDeviceEventEmitter (re-emitting would recurse infinitely).
let bridged = false;
if (NativeOverlay && !bridged) {
  bridged = true;
  const emitter = new NativeEventEmitter(NativeOverlay);
  for (const eventName of ['navigateToPin', 'onAppReturned', 'screensaverActivity'] as const) {
    emitter.addListener(eventName, () => {});
  }
}

const OverlayServiceModule: OverlayServiceModuleType = {
  startOverlayService: (
    tapCount,
    tapTimeout,
    returnMode,
    buttonPosition,
    lockedPackage = null,
    autoRelaunch = true,
    nfcEnabled = false
  ) =>
    NativeOverlay
      ? NativeOverlay.startOverlayService(
          tapCount,
          tapTimeout,
          returnMode,
          buttonPosition,
          lockedPackage ?? '',
          Boolean(autoRelaunch),
          Boolean(nfcEnabled)
        )
      : Promise.resolve(false),
  updateInactivityConfig: (delayMs, enabled) =>
    NativeOverlay
      ? NativeOverlay.updateInactivityConfig(delayMs, enabled)
      : Promise.resolve(true),
  stopOverlayService: () =>
    NativeOverlay ? NativeOverlay.stopOverlayService() : Promise.resolve(true),
  setButtonOpacity: (opacity) =>
    NativeOverlay ? NativeOverlay.setButtonOpacity(opacity) : Promise.resolve(true),
  getButtonOpacity: () =>
    NativeOverlay ? NativeOverlay.getButtonOpacity() : Promise.resolve(0.9),
  setStatusBarEnabled: (enabled) =>
    NativeOverlay ? NativeOverlay.setStatusBarEnabled(enabled) : Promise.resolve(true),
  getStatusBarEnabled: () =>
    NativeOverlay ? NativeOverlay.getStatusBarEnabled() : Promise.resolve(false),
  setTestMode: (enabled) =>
    NativeOverlay ? NativeOverlay.setTestMode(enabled) : Promise.resolve(true),
  setBackButtonMode: (mode) =>
    NativeOverlay ? NativeOverlay.setBackButtonMode(mode) : Promise.resolve(true),
};

export default OverlayServiceModule;
