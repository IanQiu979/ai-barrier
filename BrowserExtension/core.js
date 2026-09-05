(function (root) {
  'use strict';

  function domainMatches(hostname, domains) {
    const host = String(hostname || '').toLowerCase().replace(/\.$/, '');
    return domains.some((value) => {
      const domain = String(value || '').trim().toLowerCase().replace(/^\*\./, '').replace(/\.$/, '');
      return domain && (host === domain || host.endsWith(`.${domain}`));
    });
  }

  async function sha256File(file) {
    const bytes = await file.arrayBuffer();
    const digest = await root.crypto.subtle.digest('SHA-256', bytes);
    return Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, '0')).join('');
  }

  async function classifyFiles(files, blockedHashes) {
    const blocked = [];
    const allowed = [];
    for (const file of Array.from(files)) {
      const hash = await sha256File(file);
      (blockedHashes.has(hash) ? blocked : allowed).push(file);
    }
    return { blocked, allowed };
  }

  // "No blocked hashes" is what a *failure* looks like too (an unreadable protected folder, a lost
  // native-host registration), so whether the barrier was ever configured on this machine is
  // durable state of its own, never inferred from the manifest being empty.
  function resolveProtectionState({ nativeResponse, nativeError, storedHashes, everConfigured }) {
    const configured = Boolean(everConfigured);
    // `browser uninstall` announces itself here while the host is still registered. This is the
    // only way out of the fail-closed state that does not require the user to touch the extension.
    if (nativeResponse?.retired) {
      return { ok: false, blockedHashes: [], retired: true, configured: false, previouslyConfigured: false,
               error: 'AI Barrier was uninstalled on this machine' };
    }
    if (nativeResponse && !nativeResponse.error && Array.isArray(nativeResponse.blockedHashes)) {
      return { ok: true, blockedHashes: nativeResponse.blockedHashes, source: 'native', configured: true };
    }
    const error = nativeError || nativeResponse?.error || 'native host unavailable';
    if (Array.isArray(storedHashes)) {
      return { ok: true, blockedHashes: storedHashes, source: 'imported', warning: error, configured: true };
    }
    return { ok: false, blockedHashes: [], error, configured, previouslyConfigured: configured };
  }

  // 'classify' hash the files and block the protected ones; 'block' refuse the upload outright;
  // 'warn' let it through with a banner. A machine where the barrier was never installed must
  // never be blocked by it; one where it was installed and has since broken must not fail open.
  function uploadDisposition(state) {
    if (state?.ok) return 'classify';
    return state?.previouslyConfigured ? 'block' : 'warn';
  }

  const RESET_PHRASE = 'STOP BLOCKING UPLOADS';
  const LOG_LIMIT = 50;

  // The extension's audit trail: why upload blocking changed state, and when. Shown on the options
  // page so a user can see after the fact that protection was turned off.
  function appendProtectionLog(existing, entry) {
    const log = Array.isArray(existing) ? existing : [];
    return [...log, { at: new Date().toISOString(), ...entry }].slice(-LOG_LIMIT);
  }

  const api = { domainMatches, sha256File, classifyFiles, resolveProtectionState, uploadDisposition,
                appendProtectionLog, RESET_PHRASE, LOG_LIMIT };
  root.AIBarrierCore = api;
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
})(typeof globalThis !== 'undefined' ? globalThis : this);
