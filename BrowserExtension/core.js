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

  const api = { domainMatches, sha256File, classifyFiles };
  root.AIBarrierCore = api;
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
})(typeof globalThis !== 'undefined' ? globalThis : this);
