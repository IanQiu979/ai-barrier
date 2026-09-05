'use strict';

const defaults = ['chatgpt.com', 'claude.ai', 'gemini.google.com', 'copilot.microsoft.com', 'perplexity.ai'];
const domains = document.getElementById('domains');
const status = document.getElementById('status');

const phrase = document.getElementById('reset-phrase');
const resetButton = document.getElementById('reset');
const logList = document.getElementById('log');
document.getElementById('reset-phrase-label').textContent = AIBarrierCore.RESET_PHRASE;

function renderLog(entries) {
  logList.replaceChildren();
  if (!Array.isArray(entries) || !entries.length) {
    const item = document.createElement('li');
    item.textContent = 'Nothing recorded yet.';
    logList.appendChild(item);
    return;
  }
  for (const entry of [...entries].reverse()) {
    const item = document.createElement('li');
    item.textContent = `${entry.at} — ${entry.event}: ${entry.detail}`;
    logList.appendChild(item);
  }
}

function render(value) {
  domains.value = (Array.isArray(value.domains) ? value.domains : defaults).join('\n');
  const source = Array.isArray(value.blockedHashes)
    ? `Imported fallback contains ${value.blockedHashes.length} blocked hashes.`
    : 'Using the native messaging host.';
  status.textContent = value.everConfigured
    ? `${source} This profile has seen AI Barrier working, so uploads on AI domains are refused while it is unreachable.`
    : `${source} AI Barrier has never answered in this profile, so uploads are not refused while it is unreachable.`;
  document.getElementById('reset-section').hidden = !value.everConfigured;
  renderLog(value.protectionLog);
}

chrome.storage.local.get(['domains', 'blockedHashes', 'everConfigured', 'protectionLog']).then(render);

// Typing the exact phrase is deliberate friction: this switch turns the product's core protection
// off, and a page driver that only clicks through the DOM should not satisfy it by accident.
phrase.addEventListener('input', () => {
  resetButton.disabled = phrase.value.trim() !== AIBarrierCore.RESET_PHRASE;
});

resetButton.addEventListener('click', async () => {
  if (phrase.value.trim() !== AIBarrierCore.RESET_PHRASE) return;
  if (!confirm(`Turn off AI Barrier upload blocking in this Chrome profile?\n\nProtected files will upload normally to ${defaults.join(', ')} and every other configured AI domain.`)) return;
  const { protectionLog } = await chrome.storage.local.get(['protectionLog']);
  await chrome.storage.local.set({
    protectionLog: AIBarrierCore.appendProtectionLog(protectionLog, {
      event: 'manual-reset',
      detail: 'upload blocking turned off from the options page; AI Barrier is treated as never configured here'
    })
  });
  await chrome.storage.local.remove(['everConfigured', 'blockedHashes']);
  phrase.value = '';
  resetButton.disabled = true;
  const value = await chrome.storage.local.get(['domains', 'blockedHashes', 'everConfigured', 'protectionLog']);
  render(value);
  status.textContent = 'Upload blocking is off in this profile. Run `ai-barrier browser install` and `ai-barrier browser refresh` to turn it back on.';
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
  // `everConfigured` deliberately survives: this clears the offline copy, it does not declare that
  // AI Barrier was never installed here.
  await chrome.storage.local.remove('blockedHashes');
  status.textContent = 'Imported fallback cleared; using the native messaging host.';
});
