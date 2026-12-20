# Qubrix contracts

The Solidity contracts behind [Qubrix](https://qubrix-apps.vercel.app), private liquidity on Uniswap V3, deployed on Robinhood Chain mainnet.

`ShieldedPool` keeps deposits as commitments in a Merkle tree, checks Groth16 proofs, and holds the Uniswap V3 position NFTs
itself, so a position is never tied to a user address. Everything in this repository can be rebuilt from the source byte for
byte and compared with the code that is on chain (see [Reproduce the build](#reproduce-the-build)).

> The contracts are not audited by an outside firm. Mainnet runs a guarded launch with a deposit limit and a TVL limit per token.

## Deployed on Robinhood Chain

Robinhood Chain mainnet, chain ID `4663`. Deploy block `109068956`.

| Contract | Address | Role |
| :--- | :--- | :--- |
| `ShieldedPool` | [`0xb09282Fb7ba57811299096c022d69764f149022d`](https://robinhoodchain.blockscout.com/address/0xb09282Fb7ba57811299096c022d69764f149022d) | The pool: notes, nullifiers, deposits, withdrawals and Uniswap V3 positions |
| `SpendVerifier` | [`0x89a0a54BEE97Dc19b3c66c91FE5325a0252f923C`](https://robinhoodchain.blockscout.com/address/0x89a0a54BEE97Dc19b3c66c91FE5325a0252f923C) | Groth16 verifier of the `spend` circuit (two notes in, two notes out) |
| `PositionVerifier` | [`0xD4e5386c08e9283072433148b7AAE9a36b0521bE`](https://robinhoodchain.blockscout.com/address/0xD4e5386c08e9283072433148b7AAE9a36b0521bE) | Groth16 verifier of the `position` circuit (change who owns a position) |

The pool also calls two contracts that Qubrix did not write: the Poseidon hash library `poseidon-solidity` at its fixed
CREATE2 addresses (`PoseidonT3` `0x3333333C0A88F9BE4fd23ed0536F9B6c427e3B93`, `PoseidonT4`
`0x4443338EF595F44e0121df4C21102677B142ECF0`), and Uniswap V3 (see [interfaces](https://github.com/Qubrix-apps/interfaces)).
The addresses are also in [`deployments/4663.json`](deployments/4663.json).

## ShieldedPool

| Property | Value |
| :--- | :--- |
| Upgrade path | None. No proxy, no `delegatecall` to a changeable address |
| Merkle tree | Poseidon, 20 levels, the last 100 roots stay valid. The last `65536` leaves are reserved so that exits still work when the tree is almost full |
| Notes | Only the base tokens (WETH and USDG on mainnet). `commitment = Poseidon(token, amount, ownerHash)` |
| Positions | The pool owns the Uniswap V3 NFT. The contract stores only `tokenId -> positionCommitment`, never an address |
| Platform fee | `feeBps` of the trading fees collected from a position, not of the capital. Set in the constructor: `1000` (10%) at deployment, with a hard maximum `MAX_FEE_BPS = 2000`. It cannot be changed afterwards |
| Relayers | Anyone can submit a transaction. The relayer address and its fee are inside the proof, so a relayer can only send the transaction as it is or drop it |

### Public functions

| Read or call | What it does |
| :--- | :--- |
| `transact(s, e)` | Deposit, private transfer or withdraw of a base token. `extAmount > 0` is a deposit from the caller, `< 0` a withdraw to `recipient` |
| `transactETH(s, e)` | The same with native ETH: a deposit is wrapped to WETH, a withdraw is unwrapped |
| `openPosition(s, p)` | Spends a note, swaps into the two tokens of a registered Uniswap V3 pool, mints a position and returns the change as notes |
| `increasePosition(pp, s, q)` | Adds liquidity to a position that the proof owns |
| `modifyPosition(pp, m)` | `decrease`, `collect` or `close`. The result becomes notes in the pool, never a transfer to a user address |
| `noteCommitment`, `transactHash`, `openHash`, `increaseHash`, `modifyHash`, `toPublicAmount` | Pure or view helpers that the app uses to build proofs |

Every proof is bound to its action: `actionHash = keccak256(chainId, pool, actionType, params, recipient, relayer, relayerFee, deadline) mod p`.
The contract recomputes it from the calldata, so changing the recipient, the fee or the range makes the proof fail. The chain
ID and the pool address stop a replay on another chain or another deployment, and the nullifier set stops a replay on the
same one.

### What the owner can do

The owner is a two-step `Ownable2Step` account. It can:

| Function | Effect |
| :--- | :--- |
| `setPaused(deposits, open)` | Pause deposits, or pause `open` and `increase`. Withdraw, transfer, decrease, collect and close are never paused |
| `setCaps(token, perDeposit, tvl)` | The deposit and TVL limit of a base token. `0` means no limit |
| `addPool(a, b, fee)` | Register a Uniswap V3 pool. At least one token must be a base token |
| `setPoolEnabled(id, enabled)` | Stop opening and increasing in one pool. Decrease, collect and close still work |
| `setWeth(token)` | Once only, turns on the native ETH path |

The owner cannot take funds, change the fee, change the verifiers or block an exit. There is no function for that in the
[ABI](artifacts/ShieldedPool.json), and `npm test` checks that the names of such functions do not exist.

### Deployment state

Read from the chain when this repository was prepared. The values below can be changed by the owner at any time.

| Item | Value |
| :--- | :--- |
| Owner and fee recipient | `0xDE71B854b3f59AD104739102AC27bFe14Ce4859d` |
| Base tokens | WETH `0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73` (18 decimals), USDG `0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168` (6 decimals) |
| Limits | WETH: 1 per deposit, 10 TVL. USDG: 1,000 per deposit, 10,000 TVL |
| Uniswap V3 | NonfungiblePositionManager `0x73991a25C818Bf1f1128dEAaB1492D45638DE0D3`, SwapRouter02 `0xCaf681a66D020601342297493863E78C959E5cb2` |
| Registered pools | WETH/USDG 0.01%, WETH/USDG 0.05%, SPCX/USDG 0.05%, USDG/NVDA 0.05%, WETH/SPCX 0.05% |

## Events

| Event | When |
| :--- | :--- |
| `NewCommitment(commitment, index, encryptedOutput)` | A leaf is added. The encrypted note lets the owner recover it from the chain |
| `NewNullifier(nullifier)` | A note is spent |
| `ActionNote(commitment, token, amount, ownerHash)` | A note that the contract makes from the result of an action |
| `PositionCommitted`, `PositionClosed` | A position changes its commitment or ends |
| `FeeTaken(tokenId, gross0, gross1, fee0, fee1)` | The platform fee taken from collected trading fees |
| `Paused`, `CapsSet`, `PoolAdded`, `PoolEnabled`, `WethSet` | Owner actions |

## Build and test

No Foundry is needed: Node 20 or newer is enough.

```bash
git clone https://github.com/Qubrix-apps/contracts
cd contracts
npm ci
npm test                              # rebuilds the contracts and checks the artifacts and the ABI
QUBRIX_LIVE=1 npm test                # also compares the code with Robinhood Chain
```

## Reproduce the build

Compiler `solc 0.8.28`, via-IR, optimizer on with 200 runs, EVM version `prague`, OpenZeppelin Contracts `5.1.0`. No Foundry is
needed: the script uses `solc-js`.

```bash
npm ci
npm run reproduce                     # rebuild and compare with artifacts/
node scripts/reproduce.mjs --rpc      # also compare with the code on Robinhood Chain
```

```
ShieldedPool: rebuilt bytecode matches the artifact (18018 bytes)
ShieldedPool: 0xb09282Fb7ba57811299096c022d69764f149022d on chain 4663 matches the rebuilt bytecode (immutables masked)
SpendVerifier: rebuilt bytecode matches the artifact (2231 bytes)
SpendVerifier: 0x89a0a54BEE97Dc19b3c66c91FE5325a0252f923C on chain 4663 matches the rebuilt bytecode (immutables masked)
PositionVerifier: rebuilt bytecode matches the artifact (1752 bytes)
PositionVerifier: 0xD4e5386c08e9283072433148b7AAE9a36b0521bE on chain 4663 matches the rebuilt bytecode (immutables masked)
```

The script exits with `0` when everything matches and `1` otherwise. The immutable slots (the verifier addresses, the fee
and the Poseidon addresses) are set by the constructor, so they are set to zero before the comparison. The metadata hash
at the end of the bytecode is compared as well, so the match covers the source, the settings and the dependencies.

## Layout

| Path | Contents |
| :--- | :--- |
| `src/ShieldedPool.sol` | The pool |
| `src/MerkleTreeWithHistory.sol` | The incremental Poseidon tree and its root history |
| `src/UniswapV3Adapter.sol` | The wrapper around the Uniswap V3 position manager and router |
| `src/verifiers/` | `SpendVerifier.sol` and `PositionVerifier.sol`, generated from the circuits (see [circuits](https://github.com/Qubrix-apps/circuits)) |
| `src/interfaces/` | Interfaces of Poseidon, the verifiers, the position manager and the router |
| `artifacts/` | ABI, runtime bytecode and immutable slots of the three deployed contracts |
| `deployments/4663.json` | The deployed addresses |
| `scripts/reproduce.mjs` | Rebuilds the bytecode and compares it with the artifacts and with the chain |

The sources are the exact files that were deployed and verified on Sourcify (exact match). Some comments in them are in
Indonesian: the compiler writes a hash of the source into the bytecode, so a comment cannot be translated without changing
the bytecode.

## Related

- [interfaces](https://github.com/Qubrix-apps/interfaces): ABI and addresses
- [circuits](https://github.com/Qubrix-apps/circuits): the circuits and the ceremony keys the verifiers come from
- [docs](https://github.com/Qubrix-apps/docs): how Qubrix works
- [verify](https://github.com/Qubrix-apps/verify): checks that an address runs these contracts from your own machine

## License

MIT
