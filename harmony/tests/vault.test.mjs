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

test('共享库：HAP 只加载 .txt，macOS 笔记的置顶在启动和改写后都保留', () => {
  const entries = [{ name: '工作.md', isFile: true }, { name: '备忘.txt', isFile: true }];
  const manifest = JSON.stringify({
    schemaVersion: 1,
    notes: { 工作: { file: '工作.md', createdAt: null }, '01HZTXT0000000000000000A': { file: '备忘.txt', createdAt: 1760000000000 } },
  });
  const vault = resolveVault({ entries, manifestText: manifest, extensions: ['txt'] });
  assert.deepEqual(vault.notes.map((n) => n.file), ['备忘.txt']);   // macOS 的 .md 不在 HAP 的笔记列表里
  const pinsText = JSON.stringify(['工作', '01HZTXT0000000000000000A'], null, 2);

  // 启动：只按 notes 判断会把「工作」滤掉
  assert.deepEqual(migrateLegacyPins(pinsText, vault.notes, '/data/vault'), ['01HZTXT0000000000000000A']);
  const loaded = migrateLegacyPins(pinsText, vault.notes, '/data/vault', vault.records);
  assert.deepEqual(loaded, ['01HZTXT0000000000000000A', '工作']);

  // 在 HAP 上取消「备忘」的置顶后写盘：macOS 那篇的置顶还在，写出的仍是合法的 pins
  const next = new Set(loaded);
  next.delete('01HZTXT0000000000000000A');
  const written = JSON.parse(serializePins(next, vault.notes, vault.records));
  assert.deepEqual(written, ['工作']);
  assert.equal(validatePins(written), true);

  // 不传清单的旧调用方式行为不变
  assert.deepEqual(JSON.parse(serializePins(next, vault.notes)), []);
});

test('大写扩展名的文件不加载也不改名，不会卡住整个清单的写出', () => {
  // 以前扫描不分大小写：NOTE.TXT 被当成笔记，序列化清单时却被拒 → 整个库的清单写不出来，任何一篇都存不了
  const entries = [{ name: 'NOTE.TXT', isFile: true }, { name: '正常.txt', isFile: true }];
  const vault = resolveVault({ entries, extensions: ['txt'] });
  assert.deepEqual(vault.notes.map((n) => n.file), ['正常.txt']);
  assert.deepEqual(Object.keys(vault.records), ['正常'], '大写扩展名的文件不进清单');
  const manifest = JSON.parse(serializeManifest(vault));     // 以前这里抛「内存中的清单记录无效」
  assert.equal(manifest.schemaVersion, 1);
  assert.equal(validateManifest(manifest), true);

  // 库里只有大写扩展名的文件：什么都不加载，但照样能写出（空）清单、不会报错
  const onlyUpper = resolveVault({ entries: [{ name: 'ONLY.TXT', isFile: true }], extensions: ['txt'] });
  assert.deepEqual(onlyUpper.notes, []);
  assert.equal(JSON.parse(serializeManifest(onlyUpper)).schemaVersion, 1);

  // 清单里登记着大写扩展名的记录（别处写进来的）仍按原规则拒绝，不被悄悄接受
  assert.throws(() => serializeManifest({ ...onlyUpper, records: { X: { file: 'NOTE.TXT', createdAt: null } } }), /清单记录无效/);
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
