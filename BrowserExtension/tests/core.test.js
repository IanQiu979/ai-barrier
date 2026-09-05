const test = require('node:test');
const assert = require('node:assert/strict');
const { domainMatches, sha256File, classifyFiles, resolveProtectionState, uploadDisposition } = require('../core.js');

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

test('a machine where AI Barrier was never configured is warned, never blocked', () => {
  const state = resolveProtectionState({
    nativeResponse: undefined,
    nativeError: 'Specified native messaging host not found.',
    storedHashes: undefined,
    everConfigured: undefined
  });

  assert.equal(state.ok, false);
  assert.equal(state.configured, false);
  assert.equal(state.previouslyConfigured, false);
  assert.equal(uploadDisposition(state), 'warn');
});

test('a working native host classifies uploads and records that the barrier works here', () => {
  const state = resolveProtectionState({
    nativeResponse: { blockedHashes: ['a'.repeat(64)] },
    storedHashes: undefined,
    everConfigured: undefined
  });

  assert.equal(state.ok, true);
  assert.equal(state.source, 'native');
  assert.equal(state.configured, true);
  assert.deepEqual(state.blockedHashes, ['a'.repeat(64)]);
  assert.equal(uploadDisposition(state), 'classify');
});

test('a barrier that worked here and is now unreachable fails closed', () => {
  const working = resolveProtectionState({
    nativeResponse: { blockedHashes: [] },
    everConfigured: undefined
  });
  assert.equal(working.configured, true);

  // Chrome update lost the native-messaging host registration; the durable marker survives.
  const broken = resolveProtectionState({
    nativeResponse: undefined,
    nativeError: 'Specified native messaging host not found.',
    storedHashes: undefined,
    everConfigured: working.configured
  });

  assert.equal(broken.ok, false);
  assert.equal(broken.previouslyConfigured, true);
  assert.equal(uploadDisposition(broken), 'block');
});

test('an empty blocked-hash list from a working host is not mistaken for a broken barrier', () => {
  const state = resolveProtectionState({ nativeResponse: { blockedHashes: [] }, everConfigured: true });

  assert.equal(uploadDisposition(state), 'classify');
  assert.deepEqual(state.blockedHashes, []);
});

test('an imported offline manifest also counts as configured', () => {
  const state = resolveProtectionState({
    nativeResponse: undefined,
    nativeError: 'native host unavailable',
    storedHashes: ['b'.repeat(64)],
    everConfigured: undefined
  });

  assert.equal(state.source, 'imported');
  assert.equal(state.configured, true);
  assert.equal(uploadDisposition(state), 'classify');
});
