import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import Ajv from 'ajv';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const readJson = (relative) => JSON.parse(fs.readFileSync(path.join(root, relative), 'utf8'));
const ajv = new Ajv({ allErrors: true, strict: true });

const validateManifest = ajv.compile(readJson('schemas/manifest-v1.schema.json'));
const validatePins = ajv.compile(readJson('schemas/pins-v1.schema.json'));
const validateSettings = ajv.compile(readJson('schemas/settings-v1.schema.json'));

function valid(validate, value) {
  const ok = validate(value);
  assert.equal(ok, true, JSON.stringify(validate.errors));
}

function invalid(validate, value) {
  assert.equal(validate(value), false);
}

test('Shanji Vault v1 golden examples conform to schemas', () => {
  valid(validateManifest, readJson('schemas/examples/manifest-v1.json'));
  valid(validatePins, readJson('schemas/examples/pins-v1.json'));
  valid(validateSettings, readJson('schemas/examples/settings-v1.json'));
});

test('manifest v1 keeps stable IDs separate from portable note filenames', () => {
  const manifest = readJson('schemas/examples/manifest-v1.json');
  assert.equal(manifest.notes['会议纪要'].file, '会议纪要.md');
  assert.equal(manifest.notes['01ARZ3NDEKTSV4RRFFQ69G5FAV'].file.endsWith('.txt'), true);
  assert.equal(manifest.notes['会议纪要'].createdAt, null);

  invalid(validateManifest, { ...manifest, schemaVersion: 2 });
  invalid(validateManifest, {
    schemaVersion: 1,
    notes: { 'note-1': { file: '../outside.md' } }
  });
  invalid(validateManifest, {
    schemaVersion: 1,
    notes: { 'note-1': { file: 'note.markdown' } }
  });
  invalid(validateManifest, {
    schemaVersion: 1,
    notes: { 'note-1': { file: 'note.md', createdAt: -1 } }
  });
});

test('pins v1 are unique note IDs rather than paths', () => {
  invalid(validatePins, ['same-id', 'same-id']);
  invalid(validatePins, ['/absolute/path/note.txt']);
  invalid(validatePins, ['../outside']);
});

test('settings v1 rejects legacy theme names and ambiguous line spacing units', () => {
  const settings = readJson('schemas/examples/settings-v1.json');
  invalid(validateSettings, { ...settings, theme: 'warm' });
  invalid(validateSettings, { ...settings, fontSizePx: 12 });
  invalid(validateSettings, { ...settings, lineHeightRatio: 0.8 });

  const legacySpacing = { ...settings };
  delete legacySpacing.lineHeightRatio;
  legacySpacing.lineSpacing = 7;
  invalid(validateSettings, legacySpacing);
});

test('note fixture remains plain UTF-8 Markdown without front matter', () => {
  const body = fs.readFileSync(path.join(root, 'schemas/examples/note.txt'), 'utf8');
  assert.equal(body.startsWith('# 会议纪要\n'), true);
  assert.equal(body.startsWith('---'), false);
  assert.equal(body.includes('\r'), false);
  assert.match(body, /#工作/);
});

test('history filenames use UTC milliseconds', () => {
  const pattern = /^\d{4}-\d{2}-\d{2}-\d{2}-\d{2}-\d{2}-\d{3}\.md$/;
  assert.match('2026-12-30-08-00-00-000.md', pattern);
  assert.doesNotMatch('2026-12-30T08:00:00.000Z.md', pattern);
});
