const test = require('node:test');
const assert = require('node:assert/strict');
const { domainMatches, sha256File, classifyFiles } = require('../core.js');

function file(name, contents) {
  const bytes = new TextEncoder().encode(contents);
  return { name, size: bytes.byteLength, arrayBuffer: async () => bytes.buffer };
}

test('AI domains match exact hosts and subdomains but not lookalikes', () => {
  const domains = ['chatgpt.com', 'claude.ai'];
  assert.equal(domainMatches('chatgpt.com', domains), true);
  assert.equal(domainMatches('files.chatgpt.com', domains), true);
  assert.equal(domainMatches('evilchatgpt.com', domains), false);
  assert.equal(domainMatches('example.com', domains), false);
});

test('renamed files with the same bytes are blocked by the same hash', async () => {
  const original = file('budget.txt', 'protected facts\n');
  const renamed = file('holiday-photo.dat', 'protected facts\n');
  const blocked = new Set([await sha256File(original)]);

  const result = await classifyFiles([renamed], blocked);

  assert.equal(result.blocked.length, 1);
  assert.equal(result.blocked[0].name, 'holiday-photo.dat');
  assert.equal(result.allowed.length, 0);
});

test('an unrelated file remains allowed', async () => {
  const protectedFile = file('private.txt', 'protected facts\n');
  const unrelated = file('public.txt', 'ordinary upload\n');
  const blocked = new Set([await sha256File(protectedFile)]);

  const result = await classifyFiles([unrelated], blocked);

  assert.deepEqual(result.blocked, []);
  assert.equal(result.allowed.length, 1);
  assert.equal(result.allowed[0].name, 'public.txt');
});
