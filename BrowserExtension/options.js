'use strict';

const defaults = ['chatgpt.com', 'claude.ai', 'gemini.google.com', 'copilot.microsoft.com', 'perplexity.ai'];
const domains = document.getElementById('domains');
const status = document.getElementById('status');

chrome.storage.local.get(['domains', 'blockedHashes']).then((value) => {
  domains.value = (Array.isArray(value.domains) ? value.domains : defaults).join('\n');
  status.textContent = Array.isArray(value.blockedHashes)
    ? `Imported fallback contains ${value.blockedHashes.length} blocked hashes.`
    : 'Using the native messaging host.';
});

document.getElementById('save').addEventListener('click', async () => {
  const values = [...new Set(domains.value.split(/\s+/).map((x) => x.trim().toLowerCase()).filter(Boolean))];
  await chrome.storage.local.set({ domains: values });
  status.textContent = `Saved ${values.length} domains. Reload open AI tabs for the change to take effect.`;
});

document.getElementById('manifest').addEventListener('change', async (event) => {
  try {
    const object = JSON.parse(await event.target.files[0].text());
    const all = new Set(Object.values(object.folderHashes || {}).flat());
    const allowed = new Set(object.allowedHashes || []);
    const blockedHashes = [...all].filter((hash) => /^[0-9a-f]{64}$/.test(hash) && !allowed.has(hash)).sort();
    await chrome.storage.local.set({ blockedHashes });
    status.textContent = `Imported ${blockedHashes.length} blocked hashes into this Chrome profile.`;
  } catch (error) {
    status.textContent = `Import failed: ${error}`;
  }
});

document.getElementById('clear').addEventListener('click', async () => {
  await chrome.storage.local.remove('blockedHashes');
  status.textContent = 'Imported fallback cleared; using the native messaging host.';
});
