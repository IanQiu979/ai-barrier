'use strict';

importScripts('core.js');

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
  // A user may explicitly import a path-free manifest on the options page. This also keeps
  // unpacked/headless acceptance inside its isolated Chrome profile.
  const stored = await chrome.storage.local.get(['blockedHashes', 'everConfigured']);
  const state = await new Promise((resolve) => {
    chrome.runtime.sendNativeMessage(HOST, { request: 'manifest' }, (response) => {
      resolve(AIBarrierCore.resolveProtectionState({
        nativeResponse: response,
        nativeError: chrome.runtime.lastError?.message,
        storedHashes: stored.blockedHashes,
        everConfigured: stored.everConfigured
      }));
    });
  });
  if (state.retired) {
    if (stored.everConfigured) {
      const { protectionLog } = await chrome.storage.local.get(['protectionLog']);
      await chrome.storage.local.set({
        protectionLog: AIBarrierCore.appendProtectionLog(protectionLog, {
          event: 'retired',
          detail: 'ai-barrier browser uninstall retired the native host; upload blocking is off on this profile'
        })
      });
    }
    await chrome.storage.local.remove(['everConfigured', 'blockedHashes']);
    return state;
  }
  // Remember, durably, that the barrier once worked here: a later unreachable native host is then
  // a regression to fail closed on, not an uninstalled machine to leave alone.
  if (state.configured && !stored.everConfigured) await chrome.storage.local.set({ everConfigured: true });
  return state;
}

chrome.runtime.onMessage.addListener((message, _sender, sendResponse) => {
  if (message?.type !== 'getProtectionState') return false;
  protectionState().then(sendResponse).catch((error) => sendResponse({ ok: false, blockedHashes: [], error: String(error) }));
  return true;
});
