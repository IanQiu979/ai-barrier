(function () {
  'use strict';

  const defaults = ['chatgpt.com', 'claude.ai', 'gemini.google.com', 'copilot.microsoft.com', 'perplexity.ai'];
  const gate = AIBarrierCore.createDomainGate({
    hostname: location.hostname,
    defaults,
    load: () => chrome.storage.local.get(['domains']),
    onError: (error) => console.error('[AI Barrier] could not load domain settings; using defaults', error)
  });

  const replayed = new WeakSet();

  // A live storage read inside the invalidated-context catch below throws the same error as
  // sendMessage, so it can never see this value there; keep a cached copy current instead.
  let everConfigured = false;
  try {
    chrome.storage.local.get(['everConfigured']).then((stored) => {
      everConfigured = !!stored?.everConfigured;
    }).catch(() => {});
    chrome.storage.onChanged.addListener((changes, areaName) => {
      if (areaName === 'local' && 'everConfigured' in changes) {
        everConfigured = !!changes.everConfigured.newValue;
      }
    });
  } catch (error) {}

  function banner(message, warning = false) {
    document.getElementById('ai-barrier-upload-banner')?.remove();
    const host = document.createElement('div');
    host.id = 'ai-barrier-upload-banner';
    host.setAttribute('role', 'alert');
    host.style.cssText = 'all:initial;position:fixed;z-index:2147483647;top:18px;left:50%;transform:translateX(-50%);max-width:min(640px,calc(100vw - 32px));';
    const shadow = host.attachShadow({ mode: 'open' });
    const box = document.createElement('div');
    box.textContent = message;
    box.style.cssText = `font:600 14px/1.45 -apple-system,BlinkMacSystemFont,sans-serif;color:#fff;background:${warning ? '#8a5a00' : '#8b1e2d'};padding:12px 16px;border-radius:10px;box-shadow:0 8px 30px #0005;`;
    shadow.appendChild(box);
    (document.documentElement || document).appendChild(host);
    setTimeout(() => host.remove(), 10000);
  }

  function replayChange(target, files) {
    const transfer = new DataTransfer();
    files.forEach((file) => transfer.items.add(file));
    target.files = transfer.files;
    const event = new Event('change', { bubbles: true });
    replayed.add(event);
    target.dispatchEvent(event);
  }

  function replayDrop(target, files) {
    const transfer = new DataTransfer();
    files.forEach((file) => transfer.items.add(file));
    const event = new DragEvent('drop', { bubbles: true, cancelable: true, dataTransfer: transfer });
    replayed.add(event);
    target.dispatchEvent(event);
  }

  async function inspect(event) {
    if (replayed.has(event)) return;
    if (gate.status() === 'inactive') return;
    const input = event.type === 'change' && event.target instanceof HTMLInputElement && event.target.type === 'file'
      ? event.target : null;
    const files = input ? Array.from(input.files || []) : Array.from(event.dataTransfer?.files || []);
    if (!files.length) return;

    // Hold the original event before page code receives a File. Safe uploads are replayed once
    // after hashing; protected content is consumed here.
    event.preventDefault();
    event.stopImmediatePropagation();
    if (input) input.value = '';
    // A configured *custom* domain is only known once storage has been read, and awaiting that
    // after the event propagates is too late; hold first, then let an unrelated page have its
    // upload back untouched.
    if (gate.status() === 'pending') {
      await gate.ready;
      if (gate.status() !== 'active') {
        if (input) replayChange(input, files); else replayDrop(event.target, files);
        return;
      }
    }
    try {
      const state = await chrome.runtime.sendMessage({ type: 'getProtectionState' });
      const disposition = AIBarrierCore.uploadDisposition(state);
      if (disposition === 'block') {
        banner(`AI Barrier blocked this upload: protection was configured on this machine but is now unreachable (${state?.error || 'native host unavailable'}). Re-run \`ai-barrier browser install\` to restore it.`);
        return;
      }
      if (disposition === 'warn') {
        banner(`AI Barrier could not check this upload (${state?.error || 'native host unavailable'}). The file was not classified.`, true);
        if (input) replayChange(input, files); else replayDrop(event.target, files);
        return;
      }
      const result = await AIBarrierCore.classifyFiles(files, new Set(state.blockedHashes));
      if (result.blocked.length) {
        const names = result.blocked.map((file) => file.name).join(', ');
        banner(`AI Barrier blocked protected file content: ${names}. Use \`ai-barrier browser grant <file>\` to allow this hash explicitly.`);
        return;
      }
      if (input) replayChange(input, files); else replayDrop(event.target, files);
    } catch (error) {
      // A Chrome update can invalidate the extension context mid-page, which rejects here rather
      // than returning an unreachable-host state; consult the durable marker directly so that
      // failure is still a regression to fail closed on.
      // `chrome.storage.local.get` *throws synchronously* with "Extension context invalidated" in
      // exactly this scenario, so a promise .catch never runs and the exception would escape,
      // eating the upload with no banner and no replay.
      let stored = {};
      let liveReadFailed = false;
      try {
        stored = (await chrome.storage.local.get(['everConfigured'])) || {};
      } catch (storageError) {
        stored = {};
        liveReadFailed = true;
      }
      const wasEverConfigured = liveReadFailed ? everConfigured : !!stored.everConfigured;
      // A file that could not be hashed still fails closed where the barrier was configured, but
      // it is reported as what it is rather than as a missing native host.
      if (wasEverConfigured) {
        banner(AIBarrierCore.isHashFailure(error)
          ? `AI Barrier blocked this upload: ${error.message}, so it could not be checked against protected content.`
          : `AI Barrier blocked this upload: protection was configured on this machine but is now unreachable (${error}).`);
        return;
      }
      banner(`AI Barrier could not hash this upload (${error}). The file was not classified.`, true);
      if (input) replayChange(input, files); else replayDrop(event.target, files);
    }
  }

  document.addEventListener('change', inspect, true);
  document.addEventListener('drop', inspect, true);
})();
