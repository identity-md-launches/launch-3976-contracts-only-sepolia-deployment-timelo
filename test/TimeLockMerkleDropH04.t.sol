// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropH04 as Drop} from "../src/TimeLockMerkleDropH04.sol";

contract TimeLockMerkleDropH04Test is Test {
    uint64 private constant OPEN = 1_798_664_400;
    uint64 private constant CLOSE = 1_798_750_800;
    bytes32 private constant ROOT = 0xa60e6c46735eff088421362b7d444a61f60137f376ed539c892e4377558a168a;
    address private constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    Drop private drop;
    address private alice;
    address payable private bob;
    // The pinned root is public. A zero-sibling proof with this raw leaf passes the real verifier.
    bytes32[] private emptyProof;

    function setUp() public {
        drop = new Drop();
        alice = makeAddr("Alice");
        bob = payable(makeAddr("Bob"));
    }

    function testLaunchParameters() public view {
        assertEq(drop.DROP_HOUR(), 4);
        assertEq(drop.UNLOCK_AT(), OPEN);
        assertEq(drop.EXPIRES_AT(), CLOSE);
        assertEq(drop.EXPIRES_AT() - drop.UNLOCK_AT(), 1 days);
        assertEq(drop.MERKLE_ROOT(), ROOT);
        assertEq(drop.symbol(), "TLMD04");
        assertEq(drop.totalSupply(), 0);
        assertEq(drop.owner(), OWNER);
        assertNotEq(drop.owner(), address(this));
    }

    function testFuzz_Create2DeploymentDoesNotDependOnTime(uint256 timestamp) public {
        vm.warp(timestamp);
        Drop deployed = new Drop{salt: bytes32(timestamp)}();
        assertEq(address(deployed).codehash, address(drop).codehash);
        assertEq(deployed.owner(), OWNER);
        assertEq(deployed.isWindowOpen(), timestamp >= OPEN && timestamp < CLOSE);
    }

    function testDeploymentAtExpiryDoesNotRestartWindow() public {
        vm.warp(CLOSE);
        Drop lateDrop = new Drop();
        assertFalse(lateDrop.isWindowOpen());
        vm.expectRevert(Drop.DropExpired.selector);
        lateDrop.claim(0, ROOT, emptyProof);
    }

    function testOneSecondBeforeUnlockRevertsEvenWithValidProof() public {
        vm.warp(OPEN - 1);
        assertFalse(drop.isWindowOpen());
        assertTrue(drop.verifyLeaf(ROOT, emptyProof));
        vm.expectRevert(Drop.NotYetUnlocked.selector);
        drop.claim(0, ROOT, emptyProof);
        vm.expectRevert(Drop.NotYetUnlocked.selector);
        drop.claim(0, bytes32(0), emptyProof);
        _assertUnused(0);
    }

    function testClaimAtUnlockEmitsAndLeavesEthUntouched() public {
        _deposit(1 ether);
        vm.warp(OPEN);
        assertTrue(drop.isWindowOpen());
        _assertUnused(0);
        vm.expectEmit(true, true, true, true, address(drop));
        emit Drop.DropClaimed(4, 0, alice, ROOT, OPEN);
        vm.prank(alice);
        drop.claim(0, ROOT, emptyProof);
        _assertClaim(0, alice, OPEN);
        assertEq(address(drop).balance, 1 ether);
        assertEq(alice.balance, 0);
        assertEq(drop.totalSupply(), 0);
    }

    function testClaimAtLastSecondAndExpiryTakesPrecedenceOverDuplicate() public {
        vm.warp(CLOSE - 1);
        assertTrue(drop.isWindowOpen());
        vm.prank(bob);
        drop.claim(255, ROOT, emptyProof);
        _assertClaim(255, bob, CLOSE - 1);

        vm.warp(CLOSE);
        assertFalse(drop.isWindowOpen());
        assertTrue(drop.verifyLeaf(ROOT, emptyProof));
        vm.expectRevert(Drop.DropExpired.selector);
        drop.claim(256, ROOT, emptyProof);
        vm.expectRevert(Drop.DropExpired.selector);
        drop.claim(255, bytes32(0), emptyProof);
        _assertUnused(256);
        _assertClaim(255, bob, CLOSE - 1);
    }

    function testDuplicateIndexRevertsBeforeProofAndPreservesOriginalRecord() public {
        vm.warp(OPEN);
        vm.prank(alice);
        drop.claim(4, ROOT, emptyProof);

        vm.warp(OPEN + 1);
        vm.prank(alice);
        vm.expectRevert(Drop.AlreadyClaimed.selector);
        drop.claim(4, ROOT, emptyProof);
        vm.prank(bob);
        vm.expectRevert(Drop.AlreadyClaimed.selector);
        drop.claim(4, bytes32(0), emptyProof);
        _assertClaim(4, alice, OPEN);
    }

    function testInvalidLeafAndExtraSiblingDoNotConsumeIndex() public {
        vm.warp(OPEN);
        bytes32 differentLeaf = ROOT ^ bytes32(uint256(1));
        assertFalse(drop.verifyLeaf(differentLeaf, emptyProof));
        vm.expectRevert(Drop.InvalidProof.selector);
        drop.claim(77, differentLeaf, emptyProof);
        _assertUnused(77);

        bytes32[] memory proof = new bytes32[](1);
        proof[0] = differentLeaf;
        assertFalse(drop.verifyLeaf(ROOT, proof));
        vm.expectRevert(Drop.InvalidProof.selector);
        drop.claim(77, ROOT, proof);
        _assertUnused(77);

        drop.claim(77, ROOT, emptyProof);
        _assertClaim(77, address(this), OPEN);
    }

    function testRawLeafIsReusableAcrossIndicesAndCallersAtBitmapEdges() public {
        vm.warp(OPEN);
        vm.prank(alice);
        drop.claim(255, ROOT, emptyProof);
        _assertUnused(254);
        _assertUnused(256);
        _assertUnused(type(uint256).max);
        vm.prank(bob);
        drop.claim(256, ROOT, emptyProof);
        drop.claim(type(uint256).max, ROOT, emptyProof);

        _assertClaim(255, alice, OPEN);
        _assertClaim(256, bob, OPEN);
        _assertClaim(type(uint256).max, address(this), OPEN);
        _assertUnused(0);
        _assertUnused(511);
    }

    function testFuzz_ClaimWithinWindowIsIsolated(uint256 index, address caller, uint64 offset) public {
        vm.assume(caller != address(0));
        uint64 when = OPEN + (offset % 1 days);
        vm.warp(when);
        assertTrue(drop.isWindowOpen());
        vm.prank(caller);
        drop.claim(index, ROOT, emptyProof);
        // Change just the low bit, then just the bitmap word.
        _assertUnused(index ^ 1);
        _assertUnused(index ^ 256);
        drop.claim(index ^ 1, ROOT, emptyProof);
        drop.claim(index ^ 256, ROOT, emptyProof);
        vm.expectRevert(Drop.AlreadyClaimed.selector);
        drop.claim(index, ROOT, emptyProof);
        _assertClaim(index, caller, when);
        _assertClaim(index ^ 1, address(this), when);
        _assertClaim(index ^ 256, address(this), when);
    }

    function testOnlyOwnerCanSweepStartingExactlyAtExpiry() public {
        _deposit(3 ether);
        vm.warp(CLOSE - 1);
        vm.prank(OWNER);
        vm.expectRevert(Drop.NotExpired.selector);
        drop.sweepAfterExpiry(bob);

        vm.warp(CLOSE);
        vm.expectRevert(Drop.NotOwner.selector);
        drop.sweepAfterExpiry(bob);
        assertEq(address(drop).balance, 3 ether);
        assertEq(bob.balance, 0);

        vm.expectEmit(true, false, false, true, address(drop));
        emit Drop.Swept(bob, 3 ether);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(bob);
        assertEq(address(drop).balance, 0);
        assertEq(bob.balance, 3 ether);
    }

    function testRepeatSweepPreservesClaimHistory() public {
        vm.warp(OPEN);
        vm.prank(alice);
        drop.claim(10, ROOT, emptyProof);
        _deposit(1 ether);
        vm.warp(CLOSE);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(bob);

        vm.warp(CLOSE + 1 days);
        _deposit(2 ether);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(bob);
        assertEq(address(drop).balance, 0);
        assertEq(bob.balance, 3 ether);
        _assertClaim(10, alice, OPEN);
        vm.expectRevert(Drop.DropExpired.selector);
        drop.claim(11, ROOT, emptyProof);
    }

    function testFuzz_OwnerCannotSweepBeforeExpiry(uint64 timestamp) public {
        _deposit(1 ether);
        vm.warp(timestamp % CLOSE);
        vm.prank(OWNER);
        vm.expectRevert(Drop.NotExpired.selector);
        drop.sweepAfterExpiry(bob);
        assertEq(address(drop).balance, 1 ether);
    }

    function testFuzz_LateDepositsAreSweepableOnlyByOwner(address caller, uint96 amount, uint64 delay) public {
        vm.assume(caller != OWNER);
        vm.warp(uint256(CLOSE) + delay);
        _deposit(amount);
        vm.prank(caller);
        vm.expectRevert(Drop.NotOwner.selector);
        drop.sweepAfterExpiry(bob);
        assertEq(address(drop).balance, amount);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(bob);
        assertEq(bob.balance, amount);
        assertEq(address(drop).balance, 0);
    }

    function testBadRecipientsRevertAndOwnerCanRetry() public {
        vm.warp(CLOSE);
        _deposit(2 ether);
        vm.startPrank(OWNER);
        vm.expectRevert(Drop.InvalidRecipient.selector);
        drop.sweepAfterExpiry(payable(address(0)));
        vm.expectRevert(Drop.InvalidRecipient.selector);
        drop.sweepAfterExpiry(payable(address(drop)));
        // This test contract has no payable receiver.
        vm.expectRevert(Drop.SweepFailed.selector);
        drop.sweepAfterExpiry(payable(address(this)));
        assertEq(address(drop).balance, 2 ether);
        drop.sweepAfterExpiry(bob);
        assertEq(bob.balance, 2 ether);
        // An empty sweep makes no external call.
        drop.sweepAfterExpiry(payable(address(this)));
        vm.stopPrank();
        assertEq(address(drop).balance, 0);
    }

    function testEvenOwnerCannotReenterSweep() public {
        vm.warp(CLOSE);
        _deposit(1 ether);
        // Give the owner a callback locally so the nested call also has valid authorization.
        vm.etch(OWNER, type(OwnerReceiver).runtimeCode);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(OWNER));
        assertEq(OwnerReceiver(payable(OWNER)).nestedError(), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(OWNER.balance, 1 ether);
        assertEq(address(drop).balance, 0);
    }

    function _assertUnused(uint256 index) private view {
        assertFalse(drop.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);
    }

    function _assertClaim(uint256 index, address expectedCaller, uint64 expectedTime) private view {
        assertTrue(drop.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, expectedCaller);
        assertEq(leaf, ROOT);
        assertEq(claimedAt, expectedTime);
    }

    function _deposit(uint256 amount) private {
        vm.deal(address(this), amount);
        (bool success,) = address(drop).call{value: amount}("");
        assertTrue(success);
    }
}

contract OwnerReceiver {
    bytes4 public nestedError;

    receive() external payable {
        try Drop(payable(msg.sender)).sweepAfterExpiry(payable(address(this))) {
            revert("nested sweep succeeded");
        } catch (bytes memory reason) {
            nestedError = bytes4(reason);
        }
    }
}
