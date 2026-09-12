#!/usr/bin/env node
// Loads our unpacked extension via chrome-devtools-mcp's native `install_extension` tool (CDP
// Extensions.loadUnpacked under the hood), gated behind --categoryExtensions=true. This is the
// real, headless-safe replacement for the `--load-extension` Chrome launch flag, which requires
// a visible browser restart and is not how AI Barrier's unpacked install is verified here.
import { existsSync, realpathSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { pathToFileURL } from 'node:url';

const [extensionDir] = process.argv.slice(2);
const axiExecutable = process.env.AI_BARRIER_CHROME_AXI;
if (!extensionDir || !axiExecutable) {
  throw new Error('usage: AI_BARRIER_CHROME_AXI=/path/to/chrome-devtools-axi chrome-axi-install-extension.mjs <extension-dir>');
}
if (!existsSync(extensionDir)) throw new Error(`extension directory does not exist: ${extensionDir}`);

const axiEntry = realpathSync(axiExecutable);
const client = join(dirname(axiEntry), '..', 'src', 'client.js');
const { callTool } = await import(pathToFileURL(client).href);
const result = await callTool('install_extension', { path: realpathSync(extensionDir) });
console.log(result);
