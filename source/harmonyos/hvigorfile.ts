import { appTasks } from '@ohos/hvigor-ohos-plugin';
import * as fs from 'fs';
import * as path from 'path';
import { execFileSync } from 'child_process';

function loadSigningMaterial(): Record<string, string> | null {
  const configuredPath = process.env.EXTERNAL_SIGNING_CONFIG;
  if (!configuredPath) {
    console.log('[signing] EXTERNAL_SIGNING_CONFIG absent; building unsigned package');
    return null;
  }

  const configPath = path.resolve(configuredPath);
  let material: Record<string, string>;
  try {
    material = JSON.parse(fs.readFileSync(configPath, 'utf8'));
  } catch (_) {
    throw new Error('Cannot read external signing config as JSON; signing stopped.');
  }
  if (!material || typeof material !== 'object' || Array.isArray(material)) {
    throw new Error('External signing config must be a JSON object.');
  }
  material.storePassword = process.env.SIGNING_STORE_PASSWORD || material.storePassword;
  material.keyPassword = process.env.SIGNING_KEY_PASSWORD || material.keyPassword;
  const required = ['certpath', 'storeFile', 'storePassword', 'keyAlias', 'keyPassword', 'profile'];
  for (const key of required) {
    if (typeof material[key] !== 'string' || material[key].length === 0) {
      throw new Error(`External signing config requires ${key}; signing stopped.`);
    }
  }
  for (const key of ['certpath', 'storeFile', 'profile']) {
    material[key] = path.resolve(path.dirname(configPath), material[key]);
    if (!fs.existsSync(material[key])) {
      throw new Error(`External signing material ${key} does not exist.`);
    }
  }

  // Read signed Profile metadata only. -noverify skips CA trust validation here;
  // this check grants no permission and does not establish device installability.
  let profile: {
    type?: string;
    'bundle-info'?: { 'bundle-name'?: string; 'app-identifier'?: string };
  };
  try {
    const payload = execFileSync('openssl', [
      'cms', '-verify', '-noverify', '-inform', 'DER', '-in', material.profile
    ], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
    profile = JSON.parse(payload);
  } catch (_) {
    throw new Error('Cannot decode signed Profile metadata; signing stopped.');
  }
  const appProfile = JSON.parse(fs.readFileSync(path.join(__dirname, 'AppScope/app.json5'), 'utf8'));
  const bundleName: string = appProfile.app.bundleName;
  if (profile['bundle-info']?.['bundle-name'] !== bundleName) {
    throw new Error(`Signing Profile bundle-name must match ${bundleName}; signing stopped.`);
  }
  if (process.env.REQUIRE_RELEASE_PROFILE === '1') {
    if (profile.type !== 'release') {
      throw new Error('Release APP requires a release Profile; debug Profiles cannot be used.');
    }
    const projectProfile = JSON.parse(fs.readFileSync(path.join(__dirname, 'build-profile.json5'), 'utf8'));
    const product = projectProfile.app.products.find((item: { name: string }) => item.name === 'default');
    if (product?.bundleName !== bundleName) {
      throw new Error(`Default product bundleName must match AppScope ${bundleName}; signing stopped.`);
    }
    if (material.appIdentifier !== undefined &&
      (typeof material.appIdentifier !== 'string' || material.appIdentifier.length === 0 ||
        material.appIdentifier !== profile['bundle-info']?.['app-identifier'])) {
      throw new Error('Release Profile app-identifier must match signing config appIdentifier; signing stopped.');
    }
  }
  console.log(`[signing] Profile bundle-name matches ${bundleName}; device permissions remain unverified`);
  return {
    certpath: material.certpath,
    storeFile: material.storeFile,
    storePassword: material.storePassword,
    keyAlias: material.keyAlias,
    keyPassword: material.keyPassword,
    profile: material.profile,
    signAlg: material.signAlg || 'SHA256withECDSA'
  };
}

const signingMaterial = loadSigningMaterial();

// The installed plugin's SignUtil.getSigningConfig() uses this full override
// when product.signingConfig is absent. Keep the static profile unbound so an
// absent external config means no signing, rather than an empty signing config.
export default {
  system: appTasks,
  ...(signingMaterial ? {
    config: {
      ohos: {
        overrides: {
          signingConfig: {
            type: 'HarmonyOS',
            material: signingMaterial
          }
        }
      }
    }
  } : {})
};
