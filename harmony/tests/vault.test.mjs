import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import Ajv from 'ajv';
import {
  VaultFormatError, generateNoteId, isValidNoteId, resolveVault, registerVaultNote,
  renameVaultNote, unregisterVaultNote, serializeManifest, markManifestSaved,
  migrateLegacyPins, serializePins,
} from '../entry/src/main/resources/rawfile/www/vault.mjs';
import { allocateNoteId } from '../entry/src/main/resources/rawfile/www/vault.mjs';

const fixture = JSON.parse(fs.readFileSync(new URL('fixtures/vault-cases.json', import.meta.url), 'utf8'));
const schema = JSON.parse(fs.readFileSync(new URL('../../schemas/manifest-v1.schema.json', import.meta.url), 'utf8'));
const pinsSchema = JSON.parse(fs.readFileSync(new URL('../../schemas/pins-v1.schema.json', import.meta.url), 'utf8'));
const validateManifest = new Ajv({ strict: true }).compile(schema);
const validatePins = new Ajv({ strict: true }).compile(pinsSchema);

test('v0 无清单时 macOS 只读 md、HAP 只读 txt，legacy stem 作为 ID', () => {
  const mac = resolveVault({ entries: fixture.v0.entries, extensions: ['md'] });
  assert.deepEqual(mac.notes.map((n) => [n.id, n.file]), [['macOS 专用', 'macOS 专用.md']]);
  assert.equal(mac.formatVersion, 0);
  assert.equal(mac.notes[0].createdAt, null);

  const hap = resolveVault({ entries: fixture.v0.entries, extensions: ['txt'] });
  assert.deepEqual(hap.notes.map((n) => n.id).sort(), ['会议纪要', '旧笔记']);
  assert.equal(hap.records['macOS 专用'], undefined);
  const migrated = JSON.parse(serializeManifest(hap));
  assert.equal(migrated.notes['会议纪要'].createdAt, null);
  assert.equal(validateManifest(migrated), true, JSON.stringify(validateManifest.errors));
});

test('v1 将稳定 ID 与可变 file 分离，按需接管未登记正文并保留未知字段', () => {
  let sequence = 0;
  const vault = resolveVault({
    entries: fixture.v1.entries,
    manifestText: JSON.stringify(fixture.v1.manifest),
    extensions: ['txt'],
    createId: () => `recovered-${++sequence}`,
  });
  const original = vault.notes.find((n) => n.id === '01ARZ3NDEKTSV4RRFFQ69G5FAV');
  assert.equal(original.file, '人类可读的新名字.txt');
  assert.equal(original.createdAt, null);
  assert.equal(vault.notes.find((n) => n.file === '未登记.txt').id, '未登记', '未冲突的扫描恢复沿用可确定的 legacy ID');
  assert.equal(vault.records['mac-legacy'].file, '跨平台正文.md', 'HAP 保存不能丢掉 macOS 记录');
  assert.equal(vault.notes.some((n) => n.file === '跨平台正文.md'), false, 'HAP 不自动加载 md');

  renameVaultNote(vault, original.id, '再次改名.txt');
  assert.equal(original.id, '01ARZ3NDEKTSV4RRFFQ69G5FAV');
  const serialized = JSON.parse(serializeManifest(vault));
  assert.equal(serialized.syncHint, fixture.v1.manifest.syncHint);
  assert.equal(serialized.notes[original.id].deviceHint, '保留条目扩展字段');
  assert.equal(serialized.notes[original.id].file, '再次改名.txt');
  assert.equal(validateManifest(serialized), true, JSON.stringify(validateManifest.errors));
});

test('v0 legacy ID 冲突不覆盖任一正文记录', () => {
  const vault = resolveVault({ entries: fixture.collisionEntries, createId: () => 'allocated-conflict-id' });
  assert.equal(vault.records['冲突'].file, '冲突.md');
  assert.equal(vault.records['allocated-conflict-id'].file, '冲突.txt');
  assert.equal(Object.keys(vault.records).length, 2);
  assert.equal(validateManifest(JSON.parse(serializeManifest(vault))), true);
  assert.throws(() => registerVaultNote(vault, { id: '另一个', file: '冲突.txt' }), /文件名已用于/);
  assert.throws(() => renameVaultNote(vault, 'allocated-conflict-id', '冲突.md'), /目标文件已属于/);
});

test('旧 localStorage 绝对路径只转换成库内对应 noteId，pins 写出稳定且合法', () => {
  const vault = resolveVault({ entries: fixture.v0.entries, extensions: ['txt'] });
  const pins = migrateLegacyPins(fixture.v0.legacyPins, vault.notes, fixture.notesDir);
  assert.deepEqual(pins, ['旧笔记']);
  assert.equal(validatePins(JSON.parse(serializePins(pins, vault.notes))), true);

  const v1 = resolveVault({ entries: fixture.v1.entries, manifestText: fixture.v1.manifest, extensions: ['txt'], createId: () => '新恢复ID' });
  const merged = migrateLegacyPins(fixture.v1.pinsText, v1.notes, fixture.notesDir);
  assert.deepEqual(merged, ['01ARZ3NDEKTSV4RRFFQ69G5FAV']);
  assert.equal(merged.some((id) => id.includes('/')), false);
});

test('新建分配稳定 ULID，注册后删除不影响其它记录', () => {
  const vault = resolveVault({ entries: fixture.v0.entries, extensions: ['txt'] });
  const id = generateNoteId(1760000000000, () => 0.5);
  assert.match(id, /^[0-9A-HJKMNP-TV-Z]{26}$/);
  assert.equal(allocateNoteId(vault, () => id), id);
  registerVaultNote(vault, { id, file: 'note-human.txt', createdAt: null });
  assert.equal(vault.records[id].createdAt, null);
  assert.throws(() => allocateNoteId(vault, () => id), /无法分配不冲突/, '固定随机源冲突时明确失败而不是覆盖');
});

test('高版本或坏清单不得回退成 v0 覆盖', () => {
  for (const manifest of ['{', { schemaVersion: 2, notes: {} }, { schemaVersion: 1, notes: [] }]) {
    assert.throws(() => resolveVault({ entries: fixture.v0.entries, manifestText: manifest }), VaultFormatError);
  }
});

test('删除只移除指定 ID；序列化后markManifestSaved才切到v1', () => {
  const vault = resolveVault({ entries: fixture.v0.entries, extensions: ['txt'] });
  unregisterVaultNote(vault, '旧笔记');
  assert.equal(vault.records['旧笔记'], undefined);
  assert.equal(vault.records['会议纪要'].file, '会议纪要.txt');
  assert.equal(vault.formatVersion, 0);
  markManifestSaved(vault);
  assert.equal(vault.formatVersion, 1);
  assert.equal(vault.dirty, false);
  assert.equal(isValidNoteId('../bad'), false);
  assert.equal(isValidNoteId('😀'.repeat(128)), true, '与 JSON Schema 一样按 Unicode 码点计长');
  assert.equal(isValidNoteId('😀'.repeat(129)), false);
});
