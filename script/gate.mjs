#!/usr/bin/env node
// Deploy gate (DG2) for a QuicknodeEarnProxy implementation.
//
// Usage:
//   forge build --ast --force
//   node script/gate.mjs <impl-address> [--rpc-env ETHEREUM_RPC_URL] [--chain-id 1]
//       [--audited 0x8Fa214346b389d4FE22cd4444a89924958D11807 | --audited none]
//       [--artifact out/QuicknodeEarnProxy.sol/QuicknodeEarnProxy.json] [--out out]
//       [--expect-token 0x..] [--expect-no-cctp]
//
// Checks, all with the 4 immutables masked (usdc, messageTransmitter, tokenMessenger, __self):
//   1. The forge build of this branch equals the audited implementation on chain (default: the
//      live Ethereum USDC implementation, the audited 9782b90 build). `--audited none` skips this
//      check; use it only on a local test chain.
//   2. The implementation under test equals the forge build. The CBOR tail is compared, not masked
//      (bytecodeHash = none, so it holds only the solc version).
//   3. Each immutable has one 32-byte value at all of its offsets, its high 12 bytes are zero, it
//      equals its getter, and __self equals the implementation address.
//   4. The chain id equals --chain-id (default 1). Optional: the token, and zero CCTP addresses.
//
// The RPC URL comes from the env variable that --rpc-env names (default ETHEREUM_RPC_URL). It is
// never read from argv, and RPC errors are printed without their details (they can hold the URL).
// Exit 0: GATE PASS. Exit 1: GATE FAIL. Exit 2: bad usage, a missing build or an RPC error.
import { readFileSync, readdirSync, statSync } from 'node:fs';
import { join } from 'node:path';

const LIVE_AUDITED_IMPL = '0x8Fa214346b389d4FE22cd4444a89924958D11807';
const ADDR = /^0x[0-9a-fA-F]{40}$/;
const FLAGS = new Set(['--rpc-env', '--chain-id', '--audited', '--artifact', '--out', '--expect-token']);
const SWITCHES = new Set(['--expect-no-cctp']);
const usage = 'usage: node script/gate.mjs <impl> [--rpc-env NAME] [--chain-id N] [--audited 0x..|none] [--artifact f] [--out dir] [--expect-token 0x..] [--expect-no-cctp]';
const bad = (msg) => { console.error(msg); console.error(usage); process.exit(2); };

const args = process.argv.slice(2);
const impl = args[0];
if (!ADDR.test(impl ?? '')) bad('the first argument must be the implementation address');
const opts = {};
for (let i = 1; i < args.length; i++) {
  const k = args[i];
  if (SWITCHES.has(k)) { opts[k] = true; continue; }
  if (!FLAGS.has(k)) bad('unknown argument');
  const v = args[i + 1];
  if (v === undefined || v.startsWith('--')) bad(`${k} needs a value`);
  opts[k] = v; i++;
}
const rpcEnv = opts['--rpc-env'] ?? 'ETHEREUM_RPC_URL';
if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(rpcEnv)) bad('--rpc-env takes the NAME of an env variable, not a URL');
const rpc = process.env[rpcEnv];
if (!rpc) bad(`env ${rpcEnv} is not set`);
const wantChain = Number(opts['--chain-id'] ?? '1');
if (!Number.isInteger(wantChain) || wantChain <= 0) bad('--chain-id must be a positive integer');
let audited = opts['--audited'] ?? (wantChain === 1 ? LIVE_AUDITED_IMPL : undefined);
if (audited === undefined) bad('--audited is required when --chain-id is not 1 (an address, or none)');
if (audited === 'none') {
  if (wantChain === 1) bad('--audited none is not allowed on chain 1');
  audited = null;
}
else if (!ADDR.test(audited)) bad('--audited must be an address or none');
const tok = opts['--expect-token'];
if (tok !== undefined && !ADDR.test(tok)) bad('--expect-token must be an address');

// ---- build: the forge artifact, and the immutable names from the --ast build
const outDir = opts['--out'] ?? 'out';
const artPath = opts['--artifact'] ?? join(outDir, 'QuicknodeEarnProxy.sol', 'QuicknodeEarnProxy.json');
let art;
try { art = JSON.parse(readFileSync(artPath, 'utf8')); } catch { bad(`cannot read the build artifact ${artPath}; run forge build --ast --force first`); }
if (typeof art?.deployedBytecode?.object !== 'string') bad(`the build artifact ${artPath} has no deployedBytecode; run forge build --ast --force first`);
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
try { walk(outDir); } catch { bad(`cannot read ${outDir}; run forge build --ast --force first`); }
const EXPECTED_NAMES = ['__self', 'messageTransmitter', 'tokenMessenger', 'usdc'];
const got = Object.keys(refs).map((id) => names[id]).sort();
if (got.join() !== EXPECTED_NAMES.join()) {
  console.error(`immutable names not resolved (${got.join()}); run forge build --ast --force first`);
  process.exit(2);
}

// ---- compare `code` with the build, immutables masked. Returns the immutable words of `code`.
const compare = (label, code, fail) => {
  console.log(`${label}: code bytes ${code.length}, build ${ref.length}`);
  if (code.length !== ref.length || code.length === 0) { console.log(`${label}: MISMATCH (size)`); fail.push(`${label} bytecode`); return null; }
  const a = Buffer.from(code), b = Buffer.from(ref);
  const words = {};
  for (const [aid, list] of Object.entries(refs)) {
    const n = names[aid]; const seen = new Set();
    for (const { start, length } of list) {
      if (length !== 32) fail.push(`${label}: immutable ${n} has length ${length}`);
      seen.add(a.subarray(start, start + length).toString('hex'));
      a.fill(0, start, start + length); b.fill(0, start, start + length);
    }
    if (seen.size !== 1) fail.push(`${label}: immutable ${n} differs between its own offsets`);
    const w = [...seen][0];
    if (!/^0{24}/.test(w)) fail.push(`${label}: immutable ${n} has non-zero high bytes`);
    words[n] = '0x' + w.slice(-40);
  }
  const match = a.equals(b);
  console.log(`${label}: ${match ? 'MATCH (after masking immutables)' : 'MISMATCH'}`);
  if (!match) fail.push(`${label} bytecode`);
  return match ? words : null;
};

// ---- chain
let id = 0;
const call = async (method, params) => {
  const r = await fetch(rpc, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ jsonrpc: '2.0', id: ++id, method, params }) });
  const j = await r.json();
  if (j.error) throw new Error(`${method} returned JSON-RPC error ${j.error.code}`);
  return j.result;
};
const addrOf = (word) => '0x' + word.slice(-40);
const SEL = { usdc: '0x3e413bee', messageTransmitter: '0x7b04c181', tokenMessenger: '0x46117830' };

const main = async () => {
  const fail = [];
  const chainId = parseInt(await call('eth_chainId', []), 16);
  console.log(`chain ${chainId} impl ${impl}`);
  if (chainId !== wantChain) fail.push(`chain id ${chainId} != expected ${wantChain}`);

  if (audited) {
    const code = Buffer.from((await call('eth_getCode', [audited, 'latest'])).slice(2), 'hex');
    compare(`build vs audited ${audited}`, code, fail);
  } else {
    console.log('build vs audited: SKIPPED (--audited none)');
  }

  const live = Buffer.from((await call('eth_getCode', [impl, 'latest'])).slice(2), 'hex');
  const imm = compare('impl vs build', live, fail);

  const getters = {};
  for (const [n, sel] of Object.entries(SEL)) getters[n] = addrOf(await call('eth_call', [{ to: impl, data: sel }, 'latest']));
  for (const [n, v] of Object.entries(getters)) console.log(`${n}() = ${v}`);
  if (imm) {
    for (const n of Object.keys(SEL)) if (imm[n].toLowerCase() !== getters[n].toLowerCase()) fail.push(`${n} code word != getter`);
    if (imm.__self.toLowerCase() !== impl.toLowerCase()) fail.push(`__self ${imm.__self} != impl`);
    else console.log(`__self = ${imm.__self} (equals impl)`);
  }
  if (tok && getters.usdc.toLowerCase() !== tok.toLowerCase()) fail.push(`usdc() ${getters.usdc} != expected token ${tok}`);
  if (opts['--expect-no-cctp']) for (const n of ['messageTransmitter', 'tokenMessenger']) if (!/^0x0{40}$/.test(getters[n])) fail.push(`${n}() is not zero`);
  if (fail.length) { console.log('GATE FAIL: ' + fail.join('; ')); process.exit(1); }
  console.log('GATE PASS');
};

main().catch((e) => {
  const msg = String(e?.message ?? e);
  const safe = msg.startsWith('eth_') ? msg : 'RPC request failed (details hidden: they can hold the RPC URL)';
  console.error(`GATE ERROR: ${safe}`);
  process.exit(2);
});
