import { DeviceEventEmitter, NativeEventEmitter, NativeModules } from 'react-native';
import { StorageService } from './storage';

export interface AppInfo {
  packageName: string;
  appName: string;
}

export interface AppInfoAll extends AppInfo {
  hasLauncherActivity: boolean;
}

interface IAppLauncherModule {
  launchExternalApp(packageName: string): Promise<boolean>;
  isAppInstalled(packageName: string): Promise<boolean>;
  getInstalledApps(): Promise<AppInfo[]>;
  getAllInstalledApps(): Promise<AppInfoAll[]>;
  getPackageLabel(packageName: string): Promise<string>;
  getAppIcon(packageName: string, size: number): Promise<string>;
  launchBootApps(): Promise<number>;
  startBackgroundMonitor(): Promise<boolean>;
  stopBackgroundMonitor(): Promise<boolean>;
}

const { AppLauncherModule: NativeAppLauncherModule } = NativeModules;

// Bridge native RCTEventEmitter events onto DeviceEventEmitter so KioskScreen receives them.
let bridged = false;
export const appLauncherEmitter = NativeAppLauncherModule
  ? new NativeEventEmitter(NativeAppLauncherModule)
  : DeviceEventEmitter;

// Register a no-op listener so RCTEventEmitter calls startObserving().
// Native events already dispatch via the global RCTDeviceEventEmitter (re-emitting would recurse infinitely).
if (NativeAppLauncherModule && !bridged) {
  bridged = true;
  const emitter = new NativeEventEmitter(NativeAppLauncherModule);
  emitter.addListener('onAppReturned', () => {});
}

const AppLauncherModule: IAppLauncherModule = {
  launchExternalApp: (packageName: string) =>
    NativeAppLauncherModule
      ? NativeAppLauncherModule.launchExternalApp(packageName)
      : Promise.resolve(false),
  isAppInstalled: (packageName: string) =>
    NativeAppLauncherModule
      ? NativeAppLauncherModule.isAppInstalled(packageName)
      : Promise.resolve(false),
  getInstalledApps: () =>
    NativeAppLauncherModule
      ? NativeAppLauncherModule.getInstalledApps()
      : Promise.resolve([]),
  getAllInstalledApps: () =>
    NativeAppLauncherModule
      ? NativeAppLauncherModule.getAllInstalledApps()
      : Promise.resolve([]),
  getPackageLabel: (packageName: string) =>
    NativeAppLauncherModule
      ? NativeAppLauncherModule.getPackageLabel(packageName)
      : Promise.resolve(packageName),
  getAppIcon: (packageName: string, size: number) =>
    NativeAppLauncherModule
      ? NativeAppLauncherModule.getAppIcon(packageName, size)
      : Promise.resolve(''),

  async launchBootApps(): Promise<number> {
    if (!NativeAppLauncherModule) return 0;
    try {
      const managedApps = await StorageService.getManagedApps();
      const bootApps = managedApps.filter((app) => app.launchOnBoot);
      let launched = 0;
      for (const app of bootApps) {
        try {
          await NativeAppLauncherModule.launchExternalApp(app.packageName);
          launched++;
          await new Promise<void>((resolve) => setTimeout(resolve, 800));
        } catch (error) {
          console.error(`[AppLauncherModule] Failed to launch boot app ${app.packageName}:`, error);
        }
      }
      return launched;
    } catch (error) {
      console.error('[AppLauncherModule] launchBootApps failed:', error);
      return 0;
    }
  },

  startBackgroundMonitor: () =>
    NativeAppLauncherModule
      ? NativeAppLauncherModule.startBackgroundMonitor()
      : Promise.resolve(false),
  stopBackgroundMonitor: () =>
    NativeAppLauncherModule
      ? NativeAppLauncherModule.stopBackgroundMonitor()
      : Promise.resolve(true),
};

export default AppLauncherModule;
