#!/usr/bin/env node
// chrome-devtools-axi 1.6 names this MCP argument `filePath`; chrome-devtools-mcp
// 1.8 names it `filePaths`. Keep the browser operation inside AXI's selected-page
// bridge while the two packages converge on one spelling.
import { existsSync, realpathSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { pathToFileURL } from 'node:url';

const [stampedUID, filePath] = process.argv.slice(2);
const axiExecutable = process.env.AI_BARRIER_CHROME_AXI;
if (!stampedUID || !filePath || !axiExecutable) {
  throw new Error('usage: AI_BARRIER_CHROME_AXI=/path/to/chrome-devtools-axi chrome-axi-upload.mjs <uid> <file>');
}
if (!existsSync(filePath)) throw new Error(`upload fixture does not exist: ${filePath}`);

const axiEntry = realpathSync(axiExecutable);
const client = join(dirname(axiEntry), '..', 'src', 'client.js');
const uid = stampedUID.replace(/^@?g\d+:/, '');
const { callTool } = await import(pathToFileURL(client).href);
await callTool('upload_file', { uid, filePaths: [realpathSync(filePath)] });
