# TimeLockMerkleDropH04

Hour 04 of 24 in cee.wtf’s Secret Santa (#simsanta) hourly drop, *Apollonian Gasket: Curvature (-1, 2, 2, 3) Flips Without Breaking*.

This Sepolia contract records the first successful claim for each index. It issues no token, pays no rewards and charges no fee. Callers pay network gas. `symbol()` returns `TLMD04` and `totalSupply()` always returns zero. There is no pause, proxy, upgrade, mint or token recovery path.

## What a claim proves

**Anyone can consume any unused index while the window is open.** The requested `verifyLeaf(leaf, proof)` passes the supplied `bytes32` unchanged to OpenZeppelin `MerkleProof.verify(proof, MERKLE_ROOT, leaf)`. This folds sorted pairs with Keccak-256. With no siblings, the result is the supplied leaf, so the public root itself verifies with an empty proof.

Neither the caller nor the index is checked against the leaf. Proofs can be reused across indices and transactions can be front-run. The record identifies the first successful sender only. Do not rely on it for eligibility, identity or payouts. If the event requires exclusive assignments, resolve that requirement before launch. The fixed contract cannot enforce them later.

## Deployment parameters

| Parameter | Value |
| --- | --- |
| Chain | Sepolia, chain ID `11155111` |
| Only application | `src/TimeLockMerkleDropH04.sol:TimeLockMerkleDropH04` |
| Constructor | No arguments, zero ETH, no external calls or time checks |
| Fixed `owner()` | `0x293a101C65A367263141E0F354f1c6fCD190CEf3` |
| `DROP_HOUR` | `4` |
| `UNLOCK_AT` | `1798664400` · 2026-12-30 21:00:00 UTC, inclusive |
| `EXPIRES_AT` | `1798750800` · 2026-12-31 21:00:00 UTC, exclusive for claims |
| `MERKLE_ROOT` | `0xa60e6c46735eff088421362b7d444a61f60137f376ed539c892e4377558a168a` |

The launch owner is fixed in source because the factory supplies no constructor arguments. The deployer receives no privileges. Deployment at or after expiry succeeds with claims permanently closed. The schedule never shifts. The launch service handles the manifest, factory deployment and explorer verification.

## Claim lifecycle

`isWindowOpen()` uses the timestamp of the block that includes the call. The window lasts 86,400 seconds. Submitting a transaction before expiry does not guarantee inclusion in time. `verifyLeaf` works independently of the clock and claim history.

`claim(index, leaf, proof)` accepts no ETH. Its checks run in this order.

| Condition | Error |
| --- | --- |
| Earlier than unlock | `NotYetUnlocked()` |
| At or after expiry | `DropExpired()` |
| Index already recorded | `AlreadyClaimed()` |
| Invalid proof | `InvalidProof()` |

On success the contract sets one bit per index in a packed bitmap, stores the record and emits `DropClaimed(uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt)`. Read `isClaimed(index)` and `claimRecord(index)` for the status and the tuple `(claimant, leaf, claimedAt)`. All three fields start at zero. The timestamp fits in 64 bits because successful claims precede the fixed expiry.

## After launch

- The operator should confirm the chain, deployed code, owner, root and dates before publishing the address. No initialization or setter calls are needed. Check any intended proof bundle against `verifyLeaf` before distribution.
- Plain ETH transfers are optional and accepted at any time. There is no depositor balance or refund mechanism. Avoid sending tokens. Losing access to the fixed owner can strand ETH.
- Starting at `EXPIRES_AT`, only the owner can call `sweepAfterExpiry(to)`. Choose a payable recipient other than the zero address or the vault. OpenZeppelin `ReentrancyGuard` protects the transfer of the full native balance. A failed transfer reverts the entire sweep, so the owner can retry with a different recipient. A successful transfer emits `Swept(to, amount)`. An empty sweep makes no external call. The owner can sweep later deposits again.

## Build and verification

The repository includes the required OpenZeppelin Contracts v5.4.0 sources and forge-std v1.9.7 with their licenses under `lib/`. With Foundry and the pinned compilers installed, the project builds offline. These checks require no RPC, wallet or deployment.

```sh
export FOUNDRY_FUZZ_SEED=0xb4779e989b258daeeb8d316bf0a405ab32f49a6bca2085d865e5e9d20aa9a4d5
forge fmt --check
forge test --profile solc824 --offline
forge build
forge test
```

The source targets Solidity `^0.8.24`. The `solc824` profile pins exactly 0.8.24 and builds in `out-solc824/`. The default profile pins 0.8.26 to compile the launch checks, which require that exact version. Both target Shanghai with 200 optimizer runs, Yul optimization disabled and no CBOR metadata.

Both builds produced the same ABI and the same 2,518-byte runtime, with Keccak-256 `0x2ee7874071e518c6753a08955038f7334e103e792f080a37b05f94806747cf56`. The creation code differs, so use the default launch artifact in `out/` consistently for CREATE2 address prediction and deployment.

The tests cover CREATE2 deployment at arbitrary timestamps, both window edges, revert order, record and event contents, bitmap isolation, failed proofs, ETH conservation, retries and owner reentrancy. No nonempty proof for the supplied root was provided. Successful claims use the real verifier with the root and an empty proof. The tests do not validate an off-chain tree or replace an independent review.

Forge may flag the required timestamp comparisons, the bounded timestamp cast and possible reentrancy. The claim path uses only internal library calls. The sole external call is the guarded ETH transfer, and a recipient that tries to sweep again is covered by a regression test.
