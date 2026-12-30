#!/usr/bin/env node
/**
 * Single-source version synchronization & validation script for MailIsle.
 *
 * Usage:
 *   node scripts/bump-version.mjs --check          # Verify all version files agree
 *   node scripts/bump-version.mjs 1.0.7            # Bump all version files (auto-increments build number)
 *   node scripts/bump-version.mjs 1.0.7 --build 13 # Bump with explicit Flutter build number
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');

const FILES = {
  pubspec: path.join(root, 'MailisleClient/pubspec.yaml'),
  desktopChecker: path.join(root, 'MailisleClient/lib/platform/desktop_update_checker.dart'),
  webVersion: path.join(root, 'MailisleWeb/public/version.json'),
  mcpPackage: path.join(root, 'mcp/package.json'),
  mcpIndex: path.join(root, 'mcp/index.mjs'),
  serverJson: path.join(root, 'server.json'),
  serverMcp: path.join(root, 'MailisleServer/src/main/kotlin/ac/answer/mailisle/McpServer.kt'),
  serverControllers: path.join(root, 'MailisleServer/src/main/kotlin/ac/answer/mailisle/Controllers.kt'),
  serverImap: path.join(root, 'MailisleServer/src/main/kotlin/ac/answer/mailisle/ImapSmtpGateway.kt'),
};

function readVersions() {
  const pubspecText = fs.readFileSync(FILES.pubspec, 'utf8');
  const pubMatch = pubspecText.match(/^version:\s*(\d+\.\d+\.\d+)\+(\d+)\s*$/m);
  if (!pubMatch) throw new Error('Could not parse version: X.Y.Z+N from MailisleClient/pubspec.yaml');

  const checkerText = fs.readFileSync(FILES.desktopChecker, 'utf8');
  const checkerMatch = checkerText.match(/currentAppVersion\s*=\s*'(\d+\.\d+\.\d+)'/);
  if (!checkerMatch) throw new Error('Could not parse currentAppVersion from desktop_update_checker.dart');

  const webJson = JSON.parse(fs.readFileSync(FILES.webVersion, 'utf8'));
  const mcpPkg = JSON.parse(fs.readFileSync(FILES.mcpPackage, 'utf8'));

  const mcpIndexText = fs.readFileSync(FILES.mcpIndex, 'utf8');
  const mcpIndexMatch = mcpIndexText.match(/SERVER_INFO\s*=\s*\{\s*name:\s*'mailisle-mcp',\s*version:\s*'(\d+\.\d+\.\d+)'\s*\}/);
  if (!mcpIndexMatch) throw new Error('Could not parse SERVER_INFO.version from mcp/index.mjs');

  const versions = {
    'MailisleClient/pubspec.yaml': pubMatch[1],
    'MailisleClient/lib/platform/desktop_update_checker.dart': checkerMatch[1],
    'MailisleWeb/public/version.json': webJson.version,
    'mcp/package.json': mcpPkg.version,
    'mcp/index.mjs': mcpIndexMatch[1],
  };

  if (fs.existsSync(FILES.serverJson)) {
    const serverManifest = JSON.parse(fs.readFileSync(FILES.serverJson, 'utf8'));
    versions['server.json'] = serverManifest.version;
  }

  const serverMcpText = fs.readFileSync(FILES.serverMcp, 'utf8');
  const serverMcpMatch = serverMcpText.match(/"serverInfo"\s+to\s+mapOf\("name"\s+to\s+"mailisle-mcp",\s*"version"\s+to\s+"(\d+\.\d+\.\d+)"\)/);
  if (!serverMcpMatch) throw new Error('Could not parse serverInfo version from McpServer.kt');
  versions['MailisleServer/.../McpServer.kt'] = serverMcpMatch[1];

  const controllersText = fs.readFileSync(FILES.serverControllers, 'utf8');
  const controllersMatch = controllersText.match(/"application"\s+to\s+"MailIsle",\s*"version"\s+to\s+"(\d+\.\d+\.\d+)"/);
  if (!controllersMatch) throw new Error('Could not parse health version from Controllers.kt');
  versions['MailisleServer/.../Controllers.kt'] = controllersMatch[1];

  const imapText = fs.readFileSync(FILES.serverImap, 'utf8');
  const imapMatch = imapText.match(/"name"\s+to\s+"MailIsle",\s*\n\s*"version"\s+to\s+"(\d+\.\d+\.\d+)"/);
  if (!imapMatch) throw new Error('Could not parse IMAP ID version from ImapSmtpGateway.kt');
  versions['MailisleServer/.../ImapSmtpGateway.kt'] = imapMatch[1];

  return { versions, buildNumber: Number(pubMatch[2]) };
}

function checkMode() {
  const { versions, buildNumber } = readVersions();
  const unique = new Set(Object.values(versions));
  if (unique.size !== 1) {
    console.error('Version mismatch detected across MailIsle files:');
    for (const [file, ver] of Object.entries(versions)) {
      console.error(`  ${file}: ${ver}`);
    }
    process.exit(1);
  }
  const version = [...unique][0];
  console.log(`All ${Object.keys(versions).length} MailIsle version files match: ${version} (build +${buildNumber})`);
}

function bumpMode(nextVersion, explicitBuild) {
  if (!/^\d+\.\d+\.\d+$/.test(nextVersion)) {
    console.error(`Invalid semver "${nextVersion}". Expected X.Y.Z`);
    process.exit(1);
  }
  const { buildNumber } = readVersions();
  const nextBuild = explicitBuild !== undefined ? Number(explicitBuild) : buildNumber + 1;
  if (!Number.isInteger(nextBuild) || nextBuild <= 0) {
    console.error(`Invalid build number "${explicitBuild}".`);
    process.exit(1);
  }

  // 1. MailisleClient/pubspec.yaml
  const pubspec = fs.readFileSync(FILES.pubspec, 'utf8')
    .replace(/^version:\s*\d+\.\d+\.\d+\+\d+\s*$/m, `version: ${nextVersion}+${nextBuild}`);
  fs.writeFileSync(FILES.pubspec, pubspec);

  // 2. MailisleClient/lib/platform/desktop_update_checker.dart
  const checker = fs.readFileSync(FILES.desktopChecker, 'utf8')
    .replace(/(currentAppVersion\s*=\s*')(\d+\.\d+\.\d+)(')/, `$1${nextVersion}$3`);
  fs.writeFileSync(FILES.desktopChecker, checker);

  // 3. MailisleWeb/public/version.json
  const webJson = JSON.parse(fs.readFileSync(FILES.webVersion, 'utf8'));
  webJson.version = nextVersion;
  fs.writeFileSync(FILES.webVersion, `${JSON.stringify(webJson, null, 2)}\n`);

  // 4. mcp/package.json
  const mcpPkg = JSON.parse(fs.readFileSync(FILES.mcpPackage, 'utf8'));
  mcpPkg.version = nextVersion;
  fs.writeFileSync(FILES.mcpPackage, `${JSON.stringify(mcpPkg, null, 2)}\n`);

  // 5. mcp/index.mjs
  const mcpIndex = fs.readFileSync(FILES.mcpIndex, 'utf8')
    .replace(/(SERVER_INFO\s*=\s*\{\s*name:\s*'mailisle-mcp',\s*version:\s*')(\d+\.\d+\.\d+)('\s*\})/, `$1${nextVersion}$3`);
  fs.writeFileSync(FILES.mcpIndex, mcpIndex);

  // 6. server.json (if present)
  if (fs.existsSync(FILES.serverJson)) {
    const serverManifest = JSON.parse(fs.readFileSync(FILES.serverJson, 'utf8'));
    serverManifest.version = nextVersion;
    fs.writeFileSync(FILES.serverJson, `${JSON.stringify(serverManifest, null, 2)}\n`);
  }

  // 7. MailisleServer McpServer.kt
  const serverMcp = fs.readFileSync(FILES.serverMcp, 'utf8')
    .replace(/("serverInfo"\s+to\s+mapOf\("name"\s+to\s+"mailisle-mcp",\s*"version"\s+to\s+")(\d+\.\d+\.\d+)("\))/, `$1${nextVersion}$3`);
  fs.writeFileSync(FILES.serverMcp, serverMcp);

  // 8. MailisleServer Controllers.kt
  const controllers = fs.readFileSync(FILES.serverControllers, 'utf8')
    .replace(/("application"\s+to\s+"MailIsle",\s*"version"\s+to\s+")(\d+\.\d+\.\d+)(")/, `$1${nextVersion}$3`);
  fs.writeFileSync(FILES.serverControllers, controllers);

  // 9. MailisleServer ImapSmtpGateway.kt
  const imap = fs.readFileSync(FILES.serverImap, 'utf8')
    .replace(/("name"\s+to\s+"MailIsle",\s*\n\s*"version"\s+to\s+")(\d+\.\d+\.\d+)(")/, `$1${nextVersion}$3`);
  fs.writeFileSync(FILES.serverImap, imap);

  checkMode();
}

const args = process.argv.slice(2);
if (args.includes('--check')) {
  checkMode();
} else if (args.length >= 1) {
  const buildIdx = args.indexOf('--build');
  const explicitBuild = buildIdx >= 0 ? args[buildIdx + 1] : undefined;
  bumpMode(args[0], explicitBuild);
} else {
  console.error('Usage: node scripts/bump-version.mjs --check | <X.Y.Z> [--build N]');
  process.exit(1);
}
