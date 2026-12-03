#!/usr/bin/env node
// Deploy gate (DG2): compare the runtime code of a deployed QuicknodeEarnProxy implementation
// with the forge build of this branch, after masking the 4 immutables
// (usdc, messageTransmitter, tokenMessenger, __self).
//
// Usage:
//   forge build --ast
//   node script/gate.mjs <impl-address> [--rpc-env ETHEREUM_RPC_URL]
//       [--artifact out/QuicknodeEarnProxy.sol/QuicknodeEarnProxy.json] [--out out]
//       [--expect-token 0x..] [--expect-no-cctp]
//
// The RPC URL comes from the env variable that --rpc-env names (default ETHEREUM_RPC_URL).
// It is never read from argv and never printed.
// The CBOR tail is compared, not masked (bytecodeHash = none, so it holds only the solc version).
// Exit 0 only on MATCH and all expectations met (GATE PASS). Exit 1 on GATE FAIL. Exit 2 on bad usage.
import { readFileSync, readdirSync, statSync } from 'node:fs';
import { join } from 'node:path';

const args = process.argv.slice(2);
const impl = args[0];
const opt = (k, d) => { const i = args.indexOf(k); return i > 0 ? args[i + 1] : d; };
const usage = 'usage: node script/gate.mjs <impl> [--rpc-env NAME] [--artifact f] [--out dir] [--expect-token 0x..] [--expect-no-cctp]';
if (!/^0x[0-9a-fA-F]{40}$/.test(impl ?? '')) { console.error(usage); process.exit(2); }
const rpcEnv = opt('--rpc-env', 'ETHEREUM_RPC_URL');
const rpc = process.env[rpcEnv];
if (!rpc) { console.error(`env ${rpcEnv} is not set`); process.exit(2); }

// ---- build: the forge artifact, and the immutable names from the --ast build
const outDir = opt('--out', 'out');
const art = JSON.parse(readFileSync(opt('--artifact', join(outDir, 'QuicknodeEarnProxy.sol', 'QuicknodeEarnProxy.json')), 'utf8'));
const ref = Buffer.from(art.deployedBytecode.object.replace(/^0x/, ''), 'hex');
const refs = art.deployedBytecode.immutableReferences ?? {};
const wanted = new Set(Object.keys(refs));
const names = {};
const visit = (node) => {
  if (!node || typeof node !== 'object') return;
  if (Array.isArray(node)) { for (const n of node) visit(n); return; }
  if (node.nodeType === 'VariableDeclaration' && wanted.has(String(node.id))) {
    if (names[node.id] && names[node.id] !== node.name) { console.error(`AST id ${node.id} is ambiguous in ${outDir}; run forge build --ast --force`); process.exit(2); }
    names[node.id] = node.name;
  }
  for (const v of Object.values(node)) if (v && typeof v === 'object') visit(v);
};
const walk = (dir) => {
  for (const e of readdirSync(dir)) {
    const p = join(dir, e);
    if (statSync(p).isDirectory()) { if (e !== 'build-info') walk(p); continue; }
    if (!e.endsWith('.json')) continue;
    const j = JSON.parse(readFileSync(p, 'utf8'));
    if (j.ast) visit(j.ast);
  }
};
walk(outDir);
const EXPECTED_NAMES = ['__self', 'messageTransmitter', 'tokenMessenger', 'usdc'];
const got = Object.keys(refs).map((id) => names[id]).sort();
if (got.join() !== EXPECTED_NAMES.join()) {
  console.error(`immutable names not resolved (${got.join()}); run forge build --ast first`);
  process.exit(2);
}

// ---- chain
let id = 0;
const call = async (method, params) => {
  const r = await fetch(rpc, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ jsonrpc: '2.0', id: ++id, method, params }) });
  const j = await r.json(); if (j.error) throw new Error(`${method}: ${j.error.message}`); return j.result;
};
const addrOf = (word) => '0x' + word.slice(-40);
const SEL = { usdc: '0x3e413bee', messageTransmitter: '0x7b04c181', tokenMessenger: '0x46117830' };

const chainId = parseInt(await call('eth_chainId', []), 16);
const live = Buffer.from((await call('eth_getCode', [impl, 'latest'])).slice(2), 'hex');
const fail = [];
console.log(`chain ${chainId} impl ${impl}`);
console.log(`code bytes live=${live.length} build=${ref.length}`);
let match = live.length === ref.length && live.length > 0;
const imm = {};
if (match) {
  const a = Buffer.from(live), b = Buffer.from(ref);
  for (const [aid, list] of Object.entries(refs)) {
    const n = names[aid]; const seen = new Set();
    for (const { start, length } of list) { seen.add(a.subarray(start, start + length).toString('hex')); a.fill(0, start, start + length); b.fill(0, start, start + length); }
    if (seen.size !== 1) fail.push(`immutable ${n} differs between its own offsets`);
    imm[n] = '0x' + [...seen][0].slice(-40);
  }
  match = a.equals(b);
}
console.log(match ? 'MATCH (after masking immutables)' : 'MISMATCH');
if (!match) fail.push('bytecode');

const getters = {};
for (const [n, sel] of Object.entries(SEL)) getters[n] = addrOf(await call('eth_call', [{ to: impl, data: sel }, 'latest']));
for (const [n, v] of Object.entries(getters)) console.log(`${n}() = ${v}`);
if (match) {
  for (const n of Object.keys(SEL)) if (imm[n]?.toLowerCase() !== getters[n].toLowerCase()) fail.push(`${n} code word != getter`);
  if (imm.__self?.toLowerCase() !== impl.toLowerCase()) fail.push(`__self ${imm.__self} != impl`);
  else console.log(`__self = ${imm.__self} (equals impl)`);
}
const tok = opt('--expect-token');
if (tok && getters.usdc.toLowerCase() !== tok.toLowerCase()) fail.push(`usdc() ${getters.usdc} != expected token ${tok}`);
if (args.includes('--expect-no-cctp')) for (const n of ['messageTransmitter', 'tokenMessenger']) if (!/^0x0{40}$/.test(getters[n])) fail.push(`${n}() is not zero`);
if (fail.length) { console.log('GATE FAIL: ' + fail.join('; ')); process.exit(1); }
console.log('GATE PASS');
