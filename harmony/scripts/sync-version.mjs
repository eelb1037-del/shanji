#!/usr/bin/env node
// 从主仓 package.json 同步 HAP 的版本号，保证 Mac 与 Harmony 只有一份版本来源。
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const harmonyDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const coreDir = path.resolve(harmonyDir, '..');
const pkg = JSON.parse(fs.readFileSync(path.join(coreDir, 'package.json'), 'utf8'));
const version = pkg.version;
const match = /^(\d+)\.(\d+)\.(\d+)$/.exec(version || '');
if (!match) throw new Error(`不支持的版本号：${version}`);
const versionCode = Number(match[1]) * 1000000 + Number(match[2]) * 1000 + Number(match[3]);

function edit(relative, pattern, replacement) {
  const file = path.join(harmonyDir, relative);
  const before = fs.readFileSync(file, 'utf8');
  if (!pattern.test(before)) throw new Error(`版本字段未找到：${relative} ${pattern}`);
  const after = before.replace(pattern, replacement);
  if (after !== before) fs.writeFileSync(file, after);
}

edit('AppScope/app.json5', /("versionCode"\s*:\s*)\d+/, (_, prefix) => `${prefix}${versionCode}`);
edit('AppScope/app.json5', /("versionName"\s*:\s*")[^"]+(")/, (_, a, b) => `${a}${version}${b}`);
edit('oh-package.json5', /("version"\s*:\s*")[^"]+(")/, (_, a, b) => `${a}${version}${b}`);
edit('entry/src/main/ets/bridge/NativeBridge.ets', /(appVersion:\s*')[^']+(')/, (_, a, b) => `${a}${version}${b}`);
console.log(`Synced Harmony version: ${version} (versionCode ${versionCode})`);
