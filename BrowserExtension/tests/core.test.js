const test = require('node:test');
const assert = require('node:assert/strict');
const { domainMatches, createDomainGate, sha256File, classifyFiles, isHashFailure, resolveProtectionState, uploadDisposition, appendProtectionLog, LOG_LIMIT } = require('../core.js');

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

test('a retired native host releases the fail-closed state instead of blocking forever', () => {
  const working = resolveProtectionState({ nativeResponse: { blockedHashes: ['a'.repeat(64)] } });
  assert.equal(working.configured, true);

  // `ai-barrier browser uninstall` announces itself while the host is still registered.
  const retired = resolveProtectionState({
    nativeResponse: { retired: true, blockedHashes: [] },
    everConfigured: working.configured
  });

  assert.equal(retired.retired, true);
  assert.equal(retired.previouslyConfigured, false);
  assert.equal(retired.configured, false);
  assert.equal(uploadDisposition(retired), 'warn');
});

test('a merely unreachable host is still distinguished from a retired one', () => {
  const broken = resolveProtectionState({
    nativeResponse: undefined,
    nativeError: 'Specified native messaging host not found.',
    everConfigured: true
  });

  assert.notEqual(broken.retired, true);
  assert.equal(uploadDisposition(broken), 'block');
});

test('the protection log keeps entries in order and stays bounded', () => {
  const once = appendProtectionLog(undefined, { event: 'retired', detail: 'host retired' });
  const twice = appendProtectionLog(once, { event: 'manual-reset', detail: 'turned off by hand' });

  assert.equal(twice.length, 2);
  assert.equal(twice[0].event, 'retired');
  assert.equal(twice[1].event, 'manual-reset');
  assert.ok(Date.parse(twice[1].at) > 0);

  let many = [];
  for (let i = 0; i < LOG_LIMIT + 10; i += 1) many = appendProtectionLog(many, { event: 'e', detail: String(i) });

  assert.equal(many.length, LOG_LIMIT);
  assert.equal(many[many.length - 1].detail, String(LOG_LIMIT + 9));
});

test('the domain gate is pending until the stored list is read, so nothing is judged on defaults', async () => {
  let release;
  const stored = new Promise((resolve) => { release = () => resolve({ domains: ['ai.internal.example'] }); });
  const gate = createDomainGate({
    hostname: 'ai.internal.example',
    defaults: ['chatgpt.com'],
    load: () => stored
  });

  assert.equal(gate.status(), 'pending', 'a custom domain cannot be answered from the defaults');
  release();
  await gate.ready;
  assert.equal(gate.status(), 'active');
});

test('the domain gate falls back to the defaults when storage fails', async () => {
  const errors = [];
  const gate = createDomainGate({
    hostname: 'chatgpt.com',
    defaults: ['chatgpt.com'],
    load: async () => { throw new Error('storage unavailable'); },
    onError: (error) => errors.push(String(error))
  });

  await gate.ready;
  assert.equal(gate.status(), 'active');
  assert.equal(errors.length, 1);

  const unrelated = createDomainGate({ hostname: 'example.com', defaults: ['chatgpt.com'], load: async () => ({}) });
  await unrelated.ready;
  assert.equal(unrelated.status(), 'inactive');
});

test('a file the browser cannot hand over as bytes is a hash failure, not an unreachable host', async () => {
  const unreadable = { name: 'huge.bin', arrayBuffer: async () => { throw new Error('Array buffer allocation failed'); } };

  await assert.rejects(() => classifyFiles([unreadable], new Set()), (error) => {
    assert.equal(isHashFailure(error), true);
    assert.equal(error.fileName, 'huge.bin');
    assert.match(error.message, /huge\.bin/);
    assert.match(error.message, /Array buffer allocation failed/);
    return true;
  });

  const ordinary = new Error('native host disconnected');
  assert.equal(isHashFailure(ordinary), false);
  assert.equal(typeof await sha256File(file('ok.txt', 'bytes\n')), 'string');
});
