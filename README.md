# TimeLockMerkleDropH04

Hour 04 of 24 in cee.wtf’s Secret Santa (#simsanta) hourly drop, *Apollonian Gasket: Curvature (-1, 2, 2, 3) Flips Without Breaking*.

This Sepolia contract records the first successful claim for each index, and at most one claim for each leaf. It issues no token, pays no rewards and charges no fee. Callers pay network gas. `symbol()` returns `TLMD04` and `totalSupply()` always returns zero. There is no pause, proxy, upgrade, mint or token recovery path.

## What a claim proves

A recorded claim proves that its sender presented a `bytes32` value that hashes up to `MERKLE_ROOT` through at least one sibling, and that this value had not recorded a claim before. It proves nothing more.

`verifyLeaf(leaf, proof)` is the requested raw view. It passes the supplied value unchanged to OpenZeppelin `MerkleProof.verify(proof, MERKLE_ROOT, leaf)`, which folds sorted pairs with Keccak-256. With no siblings the result is the supplied value, so the view returns `true` for the public root and an empty proof. `claim` adds two rules on top of that view.

- **A proof needs at least one sibling.** `claim` reverts `InvalidProof()` for a zero-length proof. Otherwise anyone could claim any index with the public root alone. A tree with a single leaf therefore cannot be claimed: its only leaf is the root.
- **A leaf records one claim.** Once a leaf has been accepted, `claim` reverts `AlreadyClaimed()` for that leaf at every index and from every sender. `isLeafUsed(leaf)` reports it. One observed proof cannot fill further indices.

### Limits that remain, for the requester to accept or change before launch

The brief fixes the root but not how a leaf is built, so the contract cannot recompute a leaf from the index and the caller. These follow from that and are not enforced on chain.

- **The first sender wins.** A leaf is not tied to an address. Anyone who sees a pending claim can submit the same leaf and proof first. They become the recorded claimant, and the leaf and that index are then used for good, so the member's own transaction reverts `AlreadyClaimed()` and cannot be repeated at another index.
- **The index is the caller's choice.** A leaf is not tied to an index. A valid leaf can be recorded at any unused index, including one meant for another member, who must then use a different index.
- **An inner node of the tree passes as a leaf.** It verifies with a shorter proof and is a different value from the leaves below it, so each inner node below the root can also record one claim. Records are bounded by the number of nodes in the tree, not the number of leaves.

If leaves commit to `(index, account)`, an off-chain reader can discard records whose claimant or index does not match the leaf it knows, but the contract cannot stop a copied claim from using up a member's leaf. Closing that needs the exact leaf encoding, so that `claim` can rebuild the leaf from `index` and `msg.sender`. That is a change to the source before launch. The deployed contract has no setter and cannot be upgraded. Do not rely on the records alone for identity or payouts.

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
| Index already recorded, or leaf already used | `AlreadyClaimed()` |
| Proof with no siblings, or one that does not verify | `InvalidProof()` |

On success the contract sets one bit per index in a packed bitmap, marks the leaf used, stores the record and emits `DropClaimed(uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt)`. Read `isClaimed(index)` and `claimRecord(index)` for the status and the tuple `(claimant, leaf, claimedAt)`, and `isLeafUsed(leaf)` for a leaf. All three fields start at zero. The timestamp fits in 64 bits because successful claims precede the fixed expiry.

## After launch

- The operator should confirm the chain, deployed code, owner, root and dates before publishing the address. No initialization or setter calls are needed. Check every proof in the intended bundle against `verifyLeaf` before distribution, and check that each has at least one sibling. Hand each proof to its member privately: a proof is a bearer credential until it is used.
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

Both builds produced the same ABI and the same 2,645-byte runtime, with Keccak-256 `0x4160fd44e00b6bb0383b375f88126423e80a805e9203e949278be138b7a5011d`. The creation code differs, so use the default launch artifact in `out/` consistently for CREATE2 address prediction and deployment.

The tests cover CREATE2 deployment at arbitrary timestamps, both window edges, revert order, record and event contents, bitmap isolation, failed proofs, rejection of the root with an empty proof, single use of a leaf across indices and senders, ETH conservation, retries and owner reentrancy.

No leaf or proof for the pinned root was provided, and none can be derived from the root. No test therefore records a claim against the pinned root. On the launch bytecode the tests cover the parameters, the sweep and every rejection. Successful claims run on a copy of the built runtime placed with `vm.etch`, in which only the 32-byte root constant is replaced by the root of an eight-leaf fixture tree. One test checks that restoring the constant gives back the launch runtime byte for byte. The fixture leaves are arbitrary values and do not describe the requester's tree. The tests do not validate an off-chain tree or replace an independent review.

Forge may flag the required timestamp comparisons, the bounded timestamp cast and possible reentrancy. The claim path uses only internal library calls. The sole external call is the guarded ETH transfer, and a recipient that tries to sweep again is covered by a regression test.
