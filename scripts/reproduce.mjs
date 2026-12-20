// Rebuilds the Qubrix contracts with solc-js and compares the runtime bytecode with the artifacts.
// With --rpc it also compares the code that is live on Robinhood Chain.
//
//   node scripts/reproduce.mjs                 compile and compare with artifacts/
//   node scripts/reproduce.mjs --rpc [url]     also compare with the deployed contracts
//   node scripts/reproduce.mjs --write         rewrite artifacts/ from the compile
import { readFileSync, writeFileSync, existsSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { createRequire } from "node:module";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const require = createRequire(import.meta.url);
const solc = require("solc");

export const CONTRACTS = [
  { name: "ShieldedPool", file: "src/ShieldedPool.sol" },
  { name: "SpendVerifier", file: "src/verifiers/SpendVerifier.sol" },
  { name: "PositionVerifier", file: "src/verifiers/PositionVerifier.sol" },
];
export const DEPLOYMENT = JSON.parse(readFileSync(join(root, "deployments/4663.json"), "utf8"));
export const DEFAULT_RPC = "https://rpc.mainnet.chain.robinhood.com";

/** Compiler settings of the deployed build: solc 0.8.28, via-IR, optimizer 200 runs. */
const settings = {
  // The three remappings are part of the metadata hash, so they stay as in the deployed build.
  remappings: ["@openzeppelin/=node_modules/@openzeppelin/", "forge-std/=node_modules/forge-std/src/", "poseidon-solidity/=node_modules/poseidon-solidity/"],
  optimizer: { enabled: true, runs: 200 },
  viaIR: true,
  evmVersion: "prague",
  metadata: { bytecodeHash: "ipfs" },
  outputSelection: { "*": { "*": ["abi", "evm.deployedBytecode.object", "evm.deployedBytecode.immutableReferences"] } },
};

function readSource(path) {
  const p = join(root, path);
  return existsSync(p) ? { contents: readFileSync(p, "utf8") } : { error: `File not found: ${path}` };
}

/** Compiles one contract. Source keys are project-relative, as in the deployed build, so the metadata hash matches. */
export function compile({ name, file }) {
  const input = { language: "Solidity", sources: { [file]: { content: readFileSync(join(root, file), "utf8") } }, settings };
  const out = JSON.parse(solc.compile(JSON.stringify(input), { import: readSource }));
  const errors = (out.errors || []).filter((e) => e.severity === "error");
  if (errors.length) throw new Error(errors.map((e) => e.formattedMessage).join("\n"));
  const c = out.contracts[file][name];
  return { abi: c.abi, bytecode: "0x" + c.evm.deployedBytecode.object, immutableReferences: c.evm.deployedBytecode.immutableReferences || {} };
}

/** Replaces every immutable slot with zeros, so code built with other constructor arguments compares equal. */
export function mask(hex, refs) {
  const a = hex.slice(2).split("");
  for (const list of Object.values(refs)) for (const { start, length } of list) for (let i = 0; i < length * 2; i++) a[start * 2 + i] = "0";
  return "0x" + a.join("");
}

export async function getCode(rpc, address) {
  const res = await fetch(rpc, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_getCode", params: [address, "latest"] }),
  });
  const j = await res.json();
  if (j.error) throw new Error(j.error.message);
  return j.result;
}

function main() {
  const args = process.argv.slice(2);
  const write = args.includes("--write");
  const rpcAt = args.indexOf("--rpc");
  const rpc = rpcAt >= 0 ? (args[rpcAt + 1] && !args[rpcAt + 1].startsWith("--") ? args[rpcAt + 1] : DEFAULT_RPC) : null;
  return (async () => {
    let failed = false;
    for (const c of CONTRACTS) {
      const built = compile(c);
      const path = join(root, "artifacts", `${c.name}.json`);
      if (write) {
        const artifact = {
          contractName: c.name,
          source: c.file,
          compiler: "solc 0.8.28, viaIR, optimizer 200 runs",
          address: DEPLOYMENT.contracts[c.name],
          chainId: 4663,
          abi: built.abi,
          immutableReferences: built.immutableReferences,
          deployedBytecode: built.bytecode,
        };
        writeFileSync(path, JSON.stringify(artifact, null, 2) + "\n");
        console.log(`${c.name}: wrote artifacts/${c.name}.json`);
        continue;
      }
      const artifact = JSON.parse(readFileSync(path, "utf8"));
      const same = built.bytecode === artifact.deployedBytecode;
      console.log(`${c.name}: rebuilt bytecode ${same ? "matches" : "DIFFERS from"} the artifact (${(built.bytecode.length - 2) / 2} bytes)`);
      if (!same) failed = true;
      if (rpc) {
        const address = DEPLOYMENT.contracts[c.name];
        const live = await getCode(rpc, address);
        const ok = mask(live, built.immutableReferences) === mask(built.bytecode, built.immutableReferences);
        console.log(`${c.name}: ${address} on chain 4663 ${ok ? "matches" : "DIFFERS from"} the rebuilt bytecode (immutables masked)`);
        if (!ok) failed = true;
      }
    }
    if (failed) process.exitCode = 1;
  })();
}

if (process.argv[1] === fileURLToPath(import.meta.url)) await main();
