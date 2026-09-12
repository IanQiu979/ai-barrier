// The content script is the half of the boundary that has to decide *synchronously*, inside a
// change/drop event, whether a file may reach the page. These tests load it into a stub DOM and
// drive real events through it.
const test = require('node:test');
const assert = require('node:assert/strict');
const vm = require('node:vm');
const fs = require('node:fs');
const path = require('node:path');
const { webcrypto } = require('node:crypto');

const EXTENSION = path.join(__dirname, '..');

function fileOf(name, contents) {
  const bytes = new TextEncoder().encode(contents);
  return { name, size: bytes.byteLength, arrayBuffer: async () => bytes.buffer };
}

function unreadableFile(name, message) {
  return { name, size: 1, arrayBuffer: async () => { throw new Error(message); } };
}

/// A DOM/`chrome` stub just rich enough for the content script: it records what the page would
/// have observed (banners, replayed events) and what the event saw (preventDefault).
function load({ hostname, storedDomains, domainsDelay = 0, state, everConfigured }) {
  const banners = [];
  const listeners = {};
  // Flips from false to true partway through a test, modelling a Chrome update invalidating the
  // extension context *after* injection-time reads already ran but *before* the in-flight upload
  // reaches its catch handler — the exact race the fix targets.
  const contextState = { invalidated: false };
  const element = () => ({
    style: {}, dataset: {},
    setAttribute() {}, remove() {},
    appendChild() {},
    attachShadow() { const shadow = { appendChild(child) { banners.push(child.textContent); } }; return shadow; },
    set textContent(value) { this._text = value; },
    get textContent() { return this._text; }
  });
  class HTMLInputElement {
    constructor() { this.type = 'file'; this.files = []; this.value = 'C:\\fakepath\\x'; this.replays = []; }
    dispatchEvent(event) { this.replays.push(event); return true; }
  }
  class DataTransfer {
    constructor() { this.files = []; this.items = { add: (file) => this.files.push(file) }; }
  }
  class StubEvent {
    constructor(type, init = {}) { this.type = type; Object.assign(this, init); this.defaultPrevented = false; this.stopped = 0; }
    preventDefault() { this.defaultPrevented = true; }
    stopImmediatePropagation() { this.stopped += 1; }
  }
  const sandbox = {
    console,
    setTimeout: () => 0,
    crypto: webcrypto,
    location: { hostname },
    HTMLInputElement,
    DataTransfer,
    Event: StubEvent,
    DragEvent: StubEvent,
    WeakSet,
    document: {
      documentElement: { appendChild() {} },
      getElementById: () => null,
      createElement: element,
      addEventListener(type, fn) { listeners[type] = fn; }
    },
    chrome: {
      storage: {
        local: {
          get(keys) {
            if (contextState.invalidated) return Promise.reject(new Error('Extension context invalidated.'));
            return new Promise((resolve) => {
              const answer = {};
              if (keys.includes('domains') && storedDomains) answer.domains = storedDomains;
              if (keys.includes('everConfigured') && everConfigured) answer.everConfigured = true;
              if (domainsDelay) setTimeout(() => resolve(answer), domainsDelay);
              else resolve(answer);
            });
          }
        },
        onChanged: { addListener() {} }
      },
      runtime: {
        sendMessage: async () => {
          if (contextState.invalidated) throw new Error('Extension context invalidated.');
          return state;
        }
      }
    }
  };
  const context = vm.createContext(sandbox);
  for (const name of ['core.js', 'content-script.js']) {
    vm.runInContext(fs.readFileSync(path.join(EXTENSION, name), 'utf8'), context, { filename: name });
  }
  return { listeners, banners, HTMLInputElement, StubEvent, contextState };
}

function changeEvent(harness, files) {
  const input = new harness.HTMLInputElement();
  input.files = files;
  const event = new harness.StubEvent('change', { target: input });
  return { input, event };
}

test('an upload on a custom configured domain is held before the stored domain list resolves', async () => {
  const secret = fileOf('budget.txt', 'protected facts\n');
  const digest = await webcrypto.subtle.digest('SHA-256', new TextEncoder().encode('protected facts\n'));
  const hash = Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, '0')).join('');
  const harness = load({
    hostname: 'ai.internal.example',            // not one of the built-in defaults
    storedDomains: ['ai.internal.example'],     // ... but configured by the user
    domainsDelay: 5,
    state: { ok: true, blockedHashes: [hash] }
  });
  const { input, event } = changeEvent(harness, [secret]);

  const pending = harness.listeners.change(event);

  // The decisive assertion: the event is consumed *synchronously*, before any await resumes.
  assert.equal(event.defaultPrevented, true, 'the page must not receive the File while domains load');
  assert.equal(event.stopped, 1);
  await pending;
  assert.equal(input.replays.length, 0, 'protected content is never replayed');
  assert.match(harness.banners.join('\n'), /blocked protected file content/);
});

test('a page on an unrelated domain gets its upload back untouched', async () => {
  const harness = load({
    hostname: 'example.com',
    storedDomains: ['ai.internal.example'],
    domainsDelay: 5,
    state: { ok: true, blockedHashes: [] }
  });
  const { input, event } = changeEvent(harness, [fileOf('holiday.txt', 'nothing secret\n')]);

  await harness.listeners.change(event);

  assert.equal(input.replays.length, 1, 'the upload must be handed back to the page');
  assert.deepEqual(harness.banners, []);
});

test('a file that cannot be hashed still fails closed, reported as a read failure not a lost host', async () => {
  const harness = load({
    hostname: 'chatgpt.com',
    state: { ok: true, blockedHashes: [] },
    everConfigured: true
  });
  const { input, event } = changeEvent(harness, [unreadableFile('huge.bin', 'Array buffer allocation failed')]);

  await harness.listeners.change(event);

  assert.equal(input.replays.length, 0, 'a file that could not be checked must not reach the page');
  const banner = harness.banners.join('\n');
  assert.match(banner, /huge\.bin/);
  assert.match(banner, /Array buffer allocation failed/);
  assert.doesNotMatch(banner, /unreachable/,
    'an unreadable file is not a missing native host, and the advice must not say so');
});

test('a never-configured profile is warned, not blocked, when a file cannot be hashed', async () => {
  const harness = load({
    hostname: 'chatgpt.com',
    state: { ok: true, blockedHashes: [] }
  });
  const { input, event } = changeEvent(harness, [unreadableFile('huge.bin', 'Array buffer allocation failed')]);

  await harness.listeners.change(event);

  assert.equal(input.replays.length, 1, 'a machine the barrier never protected must not be blocked');
  assert.match(harness.banners.join('\n'), /could not hash/);
});

test('a previously configured profile blocks the upload when the extension context invalidates mid-upload', async () => {
  const harness = load({
    hostname: 'chatgpt.com',
    state: { ok: true, blockedHashes: [] },
    everConfigured: true
  });
  // Let the injection-time `everConfigured` read resolve and cache its value before the context
  // invalidates, matching a real reload/update racing an in-flight upload rather than one at page load.
  await Promise.resolve();
  await Promise.resolve();
  await Promise.resolve();
  harness.contextState.invalidated = true;
  const { input, event } = changeEvent(harness, [fileOf('budget.txt', 'protected facts\n')]);

  await harness.listeners.change(event);

  assert.equal(input.replays.length, 0,
    'a machine the barrier once protected must fail closed even once storage.local.get also throws');
  assert.match(harness.banners.join('\n'), /unreachable/);
});

test('a never-configured profile still warns and replays when the extension context invalidates mid-upload', async () => {
  const harness = load({
    hostname: 'chatgpt.com',
    state: { ok: true, blockedHashes: [] }
  });
  await Promise.resolve();
  await Promise.resolve();
  await Promise.resolve();
  harness.contextState.invalidated = true;
  const { input, event } = changeEvent(harness, [fileOf('budget.txt', 'nothing secret\n')]);

  await harness.listeners.change(event);

  assert.equal(input.replays.length, 1, 'a machine the barrier never protected must not be blocked');
  assert.match(harness.banners.join('\n'), /could not hash/);
});
