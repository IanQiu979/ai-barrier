// chrome-devtools-mcp's extension tools (install_extension, list_extensions, reload_extension,
// trigger_extension_action) are gated behind --categoryExtensions=true, off by default and not
// otherwise reachable through chrome-devtools-axi's fixed CLI surface or CHROME_DEVTOOLS_AXI_*
// env vars. chrome-devtools-axi can point CHROME_DEVTOOLS_AXI_MCP_PATH at this wrapper to turn
// the flag on while otherwise deferring entirely to its normal headless launch path.
//
// This process is spawned through the MCP SDK's StdioClientTransport, which passes only its own
// curated safe-list environment (see @modelcontextprotocol/sdk's getDefaultEnvironment) to the
// child, not the caller's shell environment — a custom env var set before `chrome-devtools-axi
// start` never reaches this script. So chrome-devtools-mcp is located by path instead: first a
// worktree-local install next to this script (scripts/acceptance-m6.sh installs one there,
// keeping this task off the machine-wide npx cache shared with every other agent lane), then
// that shared npx exec cache as a last resort, exactly like chrome-devtools-axi's own fallback
// when CHROME_DEVTOOLS_AXI_MCP_PATH is unset.
import { pathToFileURL, fileURLToPath } from 'node:url';
import { existsSync, readdirSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';

const here = dirname(fileURLToPath(import.meta.url));
const local = join(here, '..', '.m6-mcp-cache', 'node_modules', 'chrome-devtools-mcp', 'build', 'src', 'bin', 'chrome-devtools-mcp.js');

let real = existsSync(local) ? local : undefined;
if (!real) {
  const cache = join(homedir(), '.npm', '_npx');
  for (const entry of existsSync(cache) ? readdirSync(cache).reverse() : []) {
    const candidate = join(cache, entry, 'node_modules', 'chrome-devtools-mcp', 'build', 'src', 'bin', 'chrome-devtools-mcp.js');
    if (existsSync(candidate)) { real = candidate; break; }
  }
}
if (!real) throw new Error('chrome-devtools-mcp.js was not found locally or in the npm exec cache');
process.argv.push('--categoryExtensions=true');
await import(pathToFileURL(real).href);
