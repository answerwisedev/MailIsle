#!/usr/bin/env node
/**
 * Verifies 100% parity between the Kotlin remote MCP server (McpServer.kt) and
 * the Node.js stdio bridge (mcp/index.mjs) by executing the live stdio bridge
 * and comparing every tool's name, title, required parameters, and safety annotations.
 */

import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const ktPath = path.join(root, 'MailisleServer/src/main/kotlin/ac/answer/mailisle/McpServer.kt');
const mjsPath = path.join(root, 'mcp/index.mjs');

function parseKotlinTools(source) {
  const listMatch = source.match(/private val allTools = listOf\(([\s\S]*?)\n    \)/);
  if (!listMatch) throw new Error('Could not locate allTools in McpServer.kt');
  const body = listMatch[1];

  const blocks = body.split(/\n        ToolDef\(/).slice(1);
  const tools = new Map();
  for (const block of blocks) {
    const name = block.match(/name\s*=\s*"([^"]+)"/)?.[1];
    const title = block.match(/title\s*=\s*"([^"]+)"/)?.[1];
    const readOnlyHint = block.match(/readOnlyHint\s*=\s*(true|false)/)?.[1];
    const destructiveHint = block.match(/destructiveHint\s*=\s*(true|false)/)?.[1];
    const idempotentHint = block.match(/idempotentHint\s*=\s*(true|false)/)?.[1];
    const openWorldHint = block.match(/openWorldHint\s*=\s*(true|false)/)?.[1];
    const reqMatch = block.match(/"required"\s*to\s*listOf\(([^)]*)\)/);
    const required = reqMatch
      ? [...reqMatch[1].matchAll(/"([^"]+)"/g)].map((m) => m[1]).sort()
      : [];
    if (!name || !title) throw new Error(`Incomplete ToolDef block in McpServer.kt: ${block.slice(0, 120)}`);
    tools.set(name, {
      name,
      title,
      required,
      annotations: {
        title,
        readOnlyHint: readOnlyHint === 'true',
        destructiveHint: destructiveHint === 'true',
        idempotentHint: idempotentHint === 'true',
        openWorldHint: openWorldHint === 'true',
      },
    });
  }
  return tools;
}

function queryStdioBridge() {
  const input = [
    JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'initialize', params: {} }),
    JSON.stringify({ jsonrpc: '2.0', method: 'notifications/initialized' }),
    JSON.stringify({ jsonrpc: '2.0', id: 2, method: 'ping' }),
    JSON.stringify({ jsonrpc: '2.0', id: 3, method: 'tools/list', params: {} }),
    JSON.stringify({ jsonrpc: '2.0', id: 4, method: 'tools/call', params: { name: 'list_accounts', arguments: {} } }),
  ].join('\n') + '\n';

  const res = spawnSync(process.execPath, [mjsPath], {
    input,
    encoding: 'utf8',
    env: { ...process.env, MAILISLE_API_TOKEN: '' },
    timeout: 10_000,
  });
  if (res.status !== 0) {
    throw new Error(`mcp/index.mjs exited with ${res.status}: ${res.stderr}`);
  }
  const responses = res.stdout.trim().split('\n').map((line) => JSON.parse(line));
  if (responses.length !== 4) {
    throw new Error(`Expected 4 JSON-RPC responses (notification produces none), got ${responses.length}`);
  }
  const [initRes, pingRes, listRes, unauthCallRes] = responses;
  if (initRes.id !== 1 || !initRes.result?.serverInfo?.name) {
    throw new Error('Invalid initialize response from mcp/index.mjs');
  }
  if (pingRes.id !== 2 || typeof pingRes.result !== 'object') {
    throw new Error('Invalid ping response from mcp/index.mjs');
  }
  if (unauthCallRes.id !== 4 || unauthCallRes.result?.isError !== true) {
    throw new Error('Expected unauthenticated tools/call to return isError=true');
  }
  return listRes.result.tools;
}

const ktTools = parseKotlinTools(fs.readFileSync(ktPath, 'utf8'));
const stdioTools = queryStdioBridge();

const errors = [];
const stdioMap = new Map(stdioTools.map((t) => [t.name, t]));

for (const name of ktTools.keys()) {
  if (!stdioMap.has(name)) errors.push(`Tool "${name}" exists in McpServer.kt but is missing from mcp/index.mjs`);
}
for (const name of stdioMap.keys()) {
  if (!ktTools.has(name)) errors.push(`Tool "${name}" exists in mcp/index.mjs but is missing from McpServer.kt`);
}

for (const [name, kt] of ktTools.entries()) {
  const js = stdioMap.get(name);
  if (!js) continue;
  if (js.title !== kt.title) {
    errors.push(`Tool "${name}" title mismatch: kt="${kt.title}" vs mjs="${js.title}"`);
  }
  const jsReq = [...(js.inputSchema?.required || [])].sort();
  if (JSON.stringify(jsReq) !== JSON.stringify(kt.required)) {
    errors.push(`Tool "${name}" required args mismatch: kt=${JSON.stringify(kt.required)} vs mjs=${JSON.stringify(jsReq)}`);
  }
  for (const key of ['title', 'readOnlyHint', 'destructiveHint', 'idempotentHint', 'openWorldHint']) {
    if (js.annotations?.[key] !== kt.annotations[key]) {
      errors.push(`Tool "${name}" annotation.${key} mismatch: kt=${kt.annotations[key]} vs mjs=${js.annotations?.[key]}`);
    }
  }
}

if (errors.length > 0) {
  console.error('MCP parity check failed:');
  for (const err of errors) console.error(`  - ${err}`);
  process.exit(1);
}

console.log(`MCP parity verified: ${ktTools.size} tools match across McpServer.kt and mcp/index.mjs.`);
