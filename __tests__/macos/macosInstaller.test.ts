import { installMacPackage, uninstallMacPackage, MacInstallerDeps } from '../../src/platform/macos/apps/macosInstaller';

function makeDeps(overrides: Partial<MacInstallerDeps['native']> = {}): {
  deps: MacInstallerDeps;
  reports: Array<{ appId: string; body: Record<string, unknown> }>;
  deleted: string[];
} {
  const reports: Array<{ appId: string; body: Record<string, unknown> }> = [];
  const deleted: string[] = [];
  const deps: MacInstallerDeps = {
    native: {
      downloadFile: jest.fn(async () => JSON.stringify({ path: 'downloads/app.zip', sha256: 'abc123' })),
      installPackage: jest.fn(async () =>
        JSON.stringify({ success: true, packageName: 'com.example.app', installedPath: '/Users/test/Applications/App.app' })
      ),
      removePackage: jest.fn(async () => JSON.stringify({ status: 'uninstalled' })),
      getSelfPackageName: jest.fn(async () => 'org.reactjs.native.FreeKiosk'),
      deleteFile: jest.fn(async (p: string) => { deleted.push(p); }),
      ...overrides,
    },
    reportStatus: jest.fn(async (appId, body) => { reports.push({ appId, body }); }),
    timeoutMs: 5000,
  };
  return { deps, reports, deleted };
}

describe('installMacPackage', () => {
  it('installs a .zip package and reports progress', async () => {
    const { deps, reports, deleted } = makeDeps();
    const res = await installMacPackage(
      {
        appId: 'app-1',
        packageName: 'com.example.app',
        downloadUrl: 'http://127.0.0.1:3000/api/agent/apps/app-1/download',
        fileName: 'TestApp.zip',
        sha256: 'ABC123',
        versionCode: 1002003,
      },
      deps
    );
    expect(res.success).toBe(true);
    expect(res.status).toBe('installed');
    expect(res.packageName).toBe('com.example.app');
    expect(reports.map((r) => r.body.status)).toEqual(['downloading', 'installing', 'installed']);
    expect(deleted).toEqual(['downloads/app.zip']);
  });

  it('accepts .dmg and .pkg extensions', async () => {
    for (const fileName of ['App.dmg', 'Installer.pkg']) {
      const { deps } = makeDeps();
      const res = await installMacPackage(
        { downloadUrl: 'https://example.com/a', fileName, packageName: 'com.example.a' },
        deps
      );
      expect(res.success).toBe(true);
    }
  });

  it('rejects unsupported file extensions', async () => {
    const { deps } = makeDeps();
    const res = await installMacPackage(
      { downloadUrl: 'https://example.com/a.apk', fileName: 'a.apk', packageName: 'com.example.a' },
      deps
    );
    expect(res.success).toBe(false);
    expect(res.error).toMatch(/zip.*dmg.*pkg/i);
  });

  it('rejects SHA-256 mismatch and deletes downloaded file', async () => {
    const { deps, reports, deleted } = makeDeps();
    const res = await installMacPackage(
      {
        appId: 'app-2',
        downloadUrl: 'https://example.com/a.zip',
        fileName: 'a.zip',
        sha256: 'deadbeef',
      },
      deps
    );
    expect(res.success).toBe(false);
    expect(res.error).toBe('SHA-256 checksum mismatch');
    expect(reports[reports.length - 1].body.status).toBe('failed');
    expect(deleted).toEqual(['downloads/app.zip']);
  });

  it('refuses self-update for FreeKiosk bundle id', async () => {
    const { deps } = makeDeps();
    const res = await installMacPackage(
      {
        downloadUrl: 'https://example.com/fk.zip',
        fileName: 'fk.zip',
        packageName: 'org.reactjs.native.FreeKiosk',
      },
      deps
    );
    expect(res.success).toBe(false);
    expect(res.error).toMatch(/self-update/i);
  });

  it('reports install failure cleanly', async () => {
    const { deps, reports } = makeDeps({
      installPackage: jest.fn(async () => JSON.stringify({ success: false, error: 'Bad zip' })),
    });
    const res = await installMacPackage(
      { appId: 'app-3', downloadUrl: 'https://example.com/bad.zip', fileName: 'bad.zip' },
      deps
    );
    expect(res.success).toBe(false);
    expect(res.error).toBe('Bad zip');
    expect(reports[reports.length - 1].body).toMatchObject({ status: 'failed', errorMessage: 'Bad zip' });
  });
});

describe('uninstallMacPackage', () => {
  it('handles uninstalled and not_installed statuses', async () => {
    const a = makeDeps();
    const res1 = await uninstallMacPackage({ appId: '1', packageName: 'com.example.a' }, a.deps);
    expect(res1.success).toBe(true);
    expect(res1.status).toBe('uninstalled');

    const b = makeDeps({
      removePackage: jest.fn(async () => JSON.stringify({ status: 'not_installed' })),
    });
    const res2 = await uninstallMacPackage({ appId: '2', packageName: 'com.example.missing' }, b.deps);
    expect(res2.success).toBe(true);
    expect(res2.status).toBe('uninstalled');
    expect(res2.message).toMatch(/not installed/i);
  });
});
