'use strict';

const HOST = 'dev.ai_barrier.browser';
const DEFAULT_DOMAINS = [
  'chatgpt.com',
  'claude.ai',
  'gemini.google.com',
  'copilot.microsoft.com',
  'perplexity.ai'
];

chrome.runtime.onInstalled.addListener(async () => {
  const current = await chrome.storage.local.get(['domains']);
  if (!Array.isArray(current.domains)) await chrome.storage.local.set({ domains: DEFAULT_DOMAINS });
});

async function protectionState() {
  const stored = await chrome.storage.local.get(['blockedHashes']);
  return new Promise((resolve) => {
    chrome.runtime.sendNativeMessage(HOST, { request: 'manifest' }, (response) => {
      const runtimeError = chrome.runtime.lastError?.message;
      if (response && !response.error && Array.isArray(response.blockedHashes)) {
        resolve({ ok: true, blockedHashes: response.blockedHashes, source: 'native' });
        return;
      }
      // A user may explicitly import a path-free manifest on the options page. This also keeps
      // unpacked/headless acceptance inside its isolated Chrome profile.
      if (Array.isArray(stored.blockedHashes)) {
        resolve({ ok: true, blockedHashes: stored.blockedHashes, source: 'imported', warning: runtimeError || response?.error });
        return;
      }
      resolve({ ok: false, blockedHashes: [], error: runtimeError || response?.error || 'native host unavailable' });
    });
  });
}

chrome.runtime.onMessage.addListener((message, _sender, sendResponse) => {
  if (message?.type !== 'getProtectionState') return false;
  protectionState().then(sendResponse).catch((error) => sendResponse({ ok: false, blockedHashes: [], error: String(error) }));
  return true;
});
