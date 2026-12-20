import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { CONTRACTS, DEPLOYMENT, DEFAULT_RPC, compile, mask, getCode } from "../scripts/reproduce.mjs";

const artifact = (name) => JSON.parse(readFileSync(new URL(`../artifacts/${name}.json`, import.meta.url), "utf8"));
const builds = new Map(CONTRACTS.map((c) => [c.name, compile(c)]));

for (const { name } of CONTRACTS) {
  test(`${name}: rebuilt runtime bytecode equals the artifact`, () => {
    assert.equal(builds.get(name).bytecode, artifact(name).deployedBytecode);
  });

  test(`${name}: the artifact address is the one in deployments/4663.json`, () => {
    assert.equal(artifact(name).address, DEPLOYMENT.contracts[name]);
    assert.match(artifact(name).address, /^0x[0-9a-fA-F]{40}$/);
  });
}

test("ShieldedPool: owner-only functions are limited to settings, never to funds", () => {
  const abi = artifact("ShieldedPool").abi;
  const names = new Set(abi.filter((x) => x.type === "function").map((x) => x.name));
  for (const expected of ["setPaused", "setWeth", "addPool", "setPoolEnabled", "setCaps", "transferOwnership", "acceptOwnership"]) {
    assert.ok(names.has(expected), `${expected} is part of the ABI`);
  }
  for (const forbidden of ["setFee", "setFeeBps", "setFeeRecipient", "setVerifier", "upgradeTo", "rescue", "sweep", "emergencyWithdraw"]) {
    assert.ok(!names.has(forbidden), `${forbidden} does not exist`);
  }
});

test("ShieldedPool: the public actions exist", () => {
  const names = new Set(artifact("ShieldedPool").abi.filter((x) => x.type === "function").map((x) => x.name));
  for (const n of ["transact", "transactETH", "openPosition", "increasePosition", "modifyPosition"]) assert.ok(names.has(n), n);
});

test("immutables are masked before the comparison", () => {
  const { bytecode, immutableReferences } = builds.get("ShieldedPool");
  assert.ok(Object.keys(immutableReferences).length > 0);
  assert.equal(mask(bytecode, immutableReferences).length, bytecode.length);
});

// Reads the chain, so it only runs when asked: QUBRIX_LIVE=1 npm test
test("deployed code on chain 4663 equals the rebuilt bytecode", { skip: !process.env.QUBRIX_LIVE }, async () => {
  for (const { name } of CONTRACTS) {
    const b = builds.get(name);
    const live = await getCode(process.env.QUBRIX_RPC || DEFAULT_RPC, DEPLOYMENT.contracts[name]);
    assert.equal(mask(live, b.immutableReferences), mask(b.bytecode, b.immutableReferences), name);
  }
});
