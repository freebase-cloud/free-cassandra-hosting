#!/usr/bin/env node
// Setup guide: https://freebase.cloud/how-to-connect-claude-to-cassandra  |  Free instance: https://freebase.cloud/free-cassandra-cloud-instance
// apply_cql.mjs - run a .cql file against a freebase.cloud Cassandra connection
// over MCP, one statement at a time.
//
//   export FREEBASE_MCP_URL="https://freebase.cloud/api/mcp/YOUR_TOKEN"
//   export FREEBASE_CONN="parcels"          # optional, defaults to parcels
//
//   node apply_cql.mjs schema.cql --dry-run       # print statements, send nothing
//   node apply_cql.mjs schema.cql                 // keyspace, tables, seed rows
//   node apply_cql.mjs access_patterns.cql --queries-only
//   node apply_cql.mjs --list                     # tables the connection can see
//   node apply_cql.mjs schema.cql --from 4        # resume after a failure
//
// Node 18 or newer for global fetch. No dependencies, on purpose: the whole
// client is about sixty lines, and you should be able to read what is being
// sent to your database.
//
// One statement at a time matters here. CQL has no transactions across
// statements - if the fifth CREATE TABLE fails, the first four exist and
// nothing rolls them back. When this script stops it tells you the index it
// stopped on, which is what --from takes.

import { readFile } from 'node:fs/promises';
import { basename, join } from 'node:path';
import process from 'node:process';

const ENDPOINT = process.env.FREEBASE_MCP_URL;
const CONN = process.env.FREEBASE_CONN ?? 'parcels';
const PROTOCOL = '2026-07-28';

if (!ENDPOINT) {
  console.error('FREEBASE_MCP_URL is not set. freebase.cloud -> Settings -> MCP -> New Token.');
  process.exit(1);
}

// --------------------------------------------------------------- MCP session

let sessionId = null;
let requestId = 0;

async function post(message, expectReply = true) {
  const headers = {
    'content-type': 'application/json',
    accept: 'application/json, text/event-stream',
    'mcp-protocol-version': PROTOCOL,
  };
  if (sessionId) headers['mcp-session-id'] = sessionId;

  const response = await fetch(ENDPOINT, {
    method: 'POST',
    headers,
    body: JSON.stringify(message),
  });

  const returned = response.headers.get('mcp-session-id');
  if (returned) sessionId = returned;

  const body = await response.text();
  if (!response.ok) throw new Error(`HTTP ${response.status}: ${body.slice(0, 300)}`);
  if (!expectReply || body.trim() === '') return null;

  // Streamable HTTP answers with JSON or with SSE frames. Take the last frame.
  if (body.startsWith('data:') || body.includes('\ndata:')) {
    const frames = body
      .split('\n')
      .filter((line) => line.startsWith('data:'))
      .map((line) => line.slice(5).trim())
      .filter((chunk) => chunk && chunk !== '[DONE]');
    return frames.length ? JSON.parse(frames.at(-1)) : null;
  }
  return JSON.parse(body);
}

async function rpc(method, params) {
  const reply = await post({ jsonrpc: '2.0', id: ++requestId, method, params });
  if (reply?.error) throw new Error(`${method}: ${reply.error.message ?? JSON.stringify(reply.error)}`);
  return reply?.result ?? {};
}

async function connect() {
  await rpc('initialize', {
    protocolVersion: PROTOCOL,
    capabilities: {},
    clientInfo: { name: 'apply_cql', version: '1.0.0' },
  });
  await post({ jsonrpc: '2.0', method: 'notifications/initialized' }, false);
}

async function callTool(name, args) {
  const result = await rpc('tools/call', { name, arguments: args });
  const text = (result.content ?? [])
    .filter((part) => part.type === 'text')
    .map((part) => part.text)
    .join('\n');
  if (result.isError) throw new Error(text || 'tool reported an error');
  return text;
}

const isRead = (statement) => /^\s*(SELECT|DESCRIBE|LIST)\b/i.test(statement);

async function execute(statement) {
  const tool = isRead(statement) ? `${CONN}_query` : `${CONN}_store`;
  return callTool(tool, { query: statement });
}

// ------------------------------------------------------------------ parsing

function splitCql(source) {
  const statements = [];
  let buffer = [];
  for (const line of source.split('\n')) {
    const trimmed = line.trim();
    if (trimmed.startsWith('--') || trimmed === '') {
      if (buffer.length === 0) continue; // comment or blank between statements
    }
    if (trimmed.startsWith('--')) continue; // comment inside a statement
    buffer.push(line);
    if (trimmed.endsWith(';')) {
      const body = buffer.join('\n').trim().replace(/;\s*$/, '').trim();
      if (body) statements.push(body);
      buffer = [];
    }
  }
  return statements;
}

const oneLine = (statement) => statement.replace(/\s+/g, ' ').trim();

function summarise(text) {
  const trimmed = (text ?? '').trim();
  if (!trimmed) return '    (no rows)';
  const lines = trimmed.split('\n');
  const shown = lines.slice(0, 8).map((line) => `    ${line.slice(0, 150)}`);
  if (lines.length > 8) shown.push(`    ... ${lines.length - 8} more lines`);
  return shown.join('\n');
}

// --------------------------------------------------------------------- main

async function main() {
  const argv = process.argv.slice(2);
  const flags = new Set(argv.filter((a) => a.startsWith('--')));
  const fromIndex = (() => {
    const raw = argv.find((a) => a.startsWith('--from'));
    if (!raw) return 1;
    const value = raw.includes('=') ? raw.split('=')[1] : argv[argv.indexOf(raw) + 1];
    return Number.parseInt(value, 10) || 1;
  })();
  const file = argv.find((a) => !a.startsWith('--') && a.endsWith('.cql'));

  await connect();

  if (flags.has('--list')) {
    console.log(await callTool(`${CONN}_list_tables`, {}));
    return;
  }

  const path = file ? join(process.cwd(), file) : join(process.cwd(), 'schema.cql');
  let source;
  try {
    source = await readFile(path, 'utf8');
  } catch {
    console.error(`cannot read ${path}`);
    console.error('Usage: node apply_cql.mjs [schema.cql|access_patterns.cql] [--dry-run] [--queries-only] [--list] [--from N]');
    process.exit(1);
  }

  let statements = splitCql(source);
  if (flags.has('--queries-only')) {
    statements = statements.filter(isRead);
  }

  console.log(`${basename(path)}: ${statements.length} statements, connection "${CONN}"\n`);

  for (let index = 0; index < statements.length; index += 1) {
    const number = index + 1;
    if (number < fromIndex) continue;
    const statement = statements[index];
    const kind = isRead(statement) ? 'read ' : 'write';
    console.log(`[${String(number).padStart(2)}] ${kind} ${oneLine(statement).slice(0, 96)}`);

    if (flags.has('--dry-run')) continue;

    try {
      const output = await execute(statement);
      if (isRead(statement)) console.log(summarise(output));
    } catch (error) {
      console.error(`\nStatement ${number} failed: ${error.message}`);
      console.error(`\n${statement}\n`);
      console.error(
        `Nothing rolled back - statements 1..${number - 1} were applied. Fix the statement\n` +
          `and resume with:  node apply_cql.mjs ${basename(path)} --from ${number}`,
      );
      process.exit(1);
    }
  }

  if (flags.has('--dry-run')) {
    console.log('\nDry run: nothing was sent.');
  } else {
    console.log('\nDone.');
  }
}

main().catch((error) => {
  console.error(error.message);
  process.exit(1);
});
