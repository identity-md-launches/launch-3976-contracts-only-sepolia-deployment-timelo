// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CommonBase} from "forge-std/Base.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH04 as Drop} from "../src/TimeLockMerkleDropH04.sol";
import {OPEN, CLOSE, OWNER} from "./helpers/DropSpec.sol";
import {MerkleFixture} from "./helpers/MerkleFixture.sol";

uint256 constant SAMPLE_COUNT = 6;

contract DropHandler is CommonBase, StdUtils {
    struct FirstClaim {
        uint256 index;
        address claimant;
        uint64 claimedAt;
        bytes32 leaf;
    }

    Drop private immutable drop;
    address[3] private actors;
    uint256[3] public expectedBalances;
    uint256 public expectedVault;
    FirstClaim[SAMPLE_COUNT] public records;
    mapping(bytes32 leaf => bool) public leafRecorded;
    bool public unexpectedResult;

    constructor(Drop vault, address[3] memory participants) {
        drop = vault;
        actors = participants;
        for (uint256 i; i < actors.length; ++i) {
            expectedBalances[i] = 100 ether;
            vm.deal(actors[i], expectedBalances[i]);
        }
        // A small set encourages duplicate attempts and collisions within a bitmap word.
        uint256[SAMPLE_COUNT] memory indices = [uint256(0), 1, 255, 256, 511, type(uint256).max];
        for (uint256 i; i < indices.length; ++i) {
            records[i].index = indices[i];
        }
    }

    function advance(uint256 secondsSeed) external {
        // Visit both ends of the window and never rewind time.
        uint256 next = block.timestamp + _bound(secondsSeed, 1 hours, 10 hours);
        if (block.timestamp < OPEN) next = OPEN;
        else if (block.timestamp == CLOSE - 1) next = CLOSE;
        else if (block.timestamp < CLOSE && next >= CLOSE) next = CLOSE - 1;
        vm.warp(next);
    }

    function deposit(uint8 actorSeed, uint256 amountSeed) external {
        uint256 i = actorSeed % actors.length;
        uint256 amount = _bound(amountSeed, 0, expectedBalances[i]);
        if (_call(actors[i], amount, "", bytes4(0))) {
            expectedBalances[i] -= amount;
            expectedVault += amount;
        }
    }

    function claim(uint8 actorSeed, uint8 indexSeed, uint8 leafSeed, uint8 kindSeed) external {
        address actor = actors[actorSeed % actors.length];
        FirstClaim storage record = records[indexSeed % records.length];
        uint256 leafNo = leafSeed % MerkleFixture.LEAVES;
        bytes32 leaf = MerkleFixture.leaf(leafNo);
        bytes32[] memory proof = MerkleFixture.proof(leafNo);
        // Most attempts are genuine. The rest are the bare root, a changed sibling or another member's proof.
        uint256 kind = kindSeed % 8;
        if (kind == 0) (leaf, proof) = (MerkleFixture.root(), new bytes32[](0));
        else if (kind == 1) proof[actorSeed % proof.length] ^= bytes32(uint256(1) << indexSeed);
        else if (kind == 2) proof = MerkleFixture.proof((leafNo + 1) % MerkleFixture.LEAVES);

        bytes4 error;
        if (block.timestamp < OPEN) error = Drop.NotYetUnlocked.selector;
        else if (block.timestamp >= CLOSE) error = Drop.DropExpired.selector;
        else if (record.claimant != address(0) || leafRecorded[leaf]) error = Drop.AlreadyClaimed.selector;
        else if (kind < 3) error = Drop.InvalidProof.selector;

        if (_call(actor, 0, abi.encodeCall(drop.claim, (record.index, leaf, proof)), error)) {
            record.claimant = actor;
            record.claimedAt = uint64(block.timestamp);
            record.leaf = leaf;
            leafRecorded[leaf] = true;
        }
    }

    function sweep(uint8 actorSeed, uint8 recipientSeed) external {
        address sender = actors[actorSeed % actors.length];
        // The handler has no payable receiver. A funded sweep to it must roll back.
        uint256 i = recipientSeed % (actors.length + 1);
        address payable to = payable(i == actors.length ? address(this) : actors[i]);
        bytes4 error;
        if (sender != OWNER) error = Drop.NotOwner.selector;
        else if (block.timestamp < CLOSE) error = Drop.NotExpired.selector;
        else if (to == address(this) && expectedVault != 0) error = Drop.SweepFailed.selector;

        if (_call(sender, 0, abi.encodeCall(drop.sweepAfterExpiry, (to)), error) && expectedVault != 0) {
            expectedBalances[i] += expectedVault;
            expectedVault = 0;
        }
    }

    // Foundry may discard reverting handler calls. Keep mismatches visible to the invariant
    // even if the vault rejected a call which should have succeeded.
    function _call(address sender, uint256 value, bytes memory data, bytes4 expectedError) private returns (bool) {
        vm.prank(sender);
        (bool ok, bytes memory result) = address(drop).call{value: value}(data);
        if (expectedError == bytes4(0)) {
            if (!ok || result.length != 0) unexpectedResult = true;
            return ok;
        }
        if (ok || result.length != 4 || bytes4(result) != expectedError) unexpectedResult = true;
        return false;
    }
}

/// forge-config: default.invariant.runs = 128
/// forge-config: default.invariant.depth = 64
contract TimeLockMerkleDropH04InvariantTest is Test {
    Drop private drop;
    DropHandler private handler;
    address[3] private actors;

    function setUp() public {
        vm.warp(OPEN - 1);
        // The built runtime with a fixture root, so the sequences can record genuine claims.
        drop = MerkleFixture.deploy();
        actors = [makeAddr("first"), makeAddr("second"), OWNER];
        handler = new DropHandler(drop, actors);
        targetContract(address(handler));
    }

    function invariant_OnlyAuthorizedSweepsReleaseDeposits() public view {
        assertFalse(handler.unexpectedResult(), "unexpected success, return value or revert");
        assertEq(address(drop).balance, handler.expectedVault(), "vault balance");
        for (uint256 i; i < actors.length; ++i) {
            assertEq(actors[i].balance, handler.expectedBalances(i), "participant balance");
        }
        assertEq(drop.owner(), OWNER);
        assertEq(drop.totalSupply(), 0);
    }

    function invariant_FirstClaimsPersistAndUnusedIndicesStayEmpty() public view {
        assertFalse(handler.unexpectedResult(), "unexpected success, return value or revert");
        assertEq(drop.isWindowOpen(), block.timestamp >= OPEN && block.timestamp < CLOSE);
        for (uint256 i; i < SAMPLE_COUNT; ++i) {
            (uint256 index, address first, uint64 when, bytes32 recorded) = handler.records(i);
            (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
            bool used = first != address(0);
            assertEq(drop.isClaimed(index), used, "bitmap");
            assertEq(claimant, first, "first claimant");
            assertEq(leaf, recorded, "stored leaf");
            assertEq(claimedAt, when, "original timestamp");
            // One leaf never fills two indices.
            for (uint256 j; used && j < i; ++j) {
                (,, uint64 otherTime, bytes32 other) = handler.records(j);
                assertTrue(otherTime == 0 || other != leaf, "leaf recorded twice");
            }
        }
        for (uint256 i; i < MerkleFixture.LEAVES; ++i) {
            bytes32 member = MerkleFixture.leaf(i);
            assertEq(drop.isLeafUsed(member), handler.leafRecorded(member), "leaf use");
        }
        assertFalse(drop.isLeafUsed(MerkleFixture.root()), "root recorded");
    }

    // A previous failed sweep or empty balance must never lock later deposits.
    function afterInvariant() public {
        if (vm.getBlockTimestamp() < CLOSE) vm.warp(CLOSE);
        (bool funded,) = address(drop).call{value: 1 wei}("");
        assertTrue(funded);
        uint256 expected = handler.expectedBalances(0) + handler.expectedVault() + 1 wei;
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(actors[0]));
        assertEq(address(drop).balance, 0);
        assertEq(actors[0].balance, expected);
        invariant_FirstClaimsPersistAndUnusedIndicesStayEmpty();
    }
}
