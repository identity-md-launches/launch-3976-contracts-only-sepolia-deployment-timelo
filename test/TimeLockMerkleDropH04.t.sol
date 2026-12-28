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
    uint256 private constant LEAVES = 8;

    // The launch bytecode with the pinned root. No nonempty proof for that root is available here.
    Drop private drop;
    // The same runtime with only the 32-byte root constant replaced, so real proofs reach the success path.
    Drop private sim;
    address private alice;
    address payable private bob;
    address private mallory;
    bytes32[] private emptyProof;

    // Fixture tree. Its leaf values are arbitrary and say nothing about the layout behind the pinned root.
    bytes32[LEAVES] private leaves;
    bytes32[LEAVES / 2] private pairs;
    bytes32[LEAVES / 4] private quads;
    bytes32 private testRoot;

    function setUp() public {
        drop = new Drop();
        alice = makeAddr("Alice");
        bob = payable(makeAddr("Bob"));
        mallory = makeAddr("Mallory");

        for (uint256 i; i < LEAVES; ++i) {
            leaves[i] = keccak256(abi.encode("TLMD04 test fixture leaf", i));
        }
        for (uint256 i; i < LEAVES / 2; ++i) {
            pairs[i] = _hashPair(leaves[2 * i], leaves[2 * i + 1]);
        }
        for (uint256 i; i < LEAVES / 4; ++i) {
            quads[i] = _hashPair(pairs[2 * i], pairs[2 * i + 1]);
        }
        testRoot = _hashPair(quads[0], quads[1]);

        // Etching over a constructed instance keeps the storage its constructor wrote.
        sim = new Drop();
        (bytes memory patched, uint256 replaced) = _swapWord(address(sim).code, ROOT, testRoot);
        assertGt(replaced, 0);
        vm.etch(address(sim), patched);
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

    function testFixtureDiffersFromLaunchCodeOnlyInTheRootConstant() public view {
        assertEq(sim.MERKLE_ROOT(), testRoot);
        assertEq(sim.UNLOCK_AT(), OPEN);
        assertEq(sim.EXPIRES_AT(), CLOSE);
        assertEq(sim.owner(), OWNER);
        assertEq(address(sim).code.length, address(drop).code.length);
        assertNotEq(address(sim).codehash, address(drop).codehash);
        (bytes memory restored,) = _swapWord(address(sim).code, testRoot, ROOT);
        assertEq(keccak256(restored), address(drop).codehash);
        for (uint256 i; i < LEAVES; ++i) {
            assertTrue(sim.verifyLeaf(leaves[i], _proof(i)));
            assertFalse(drop.verifyLeaf(leaves[i], _proof(i)));
        }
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
        assertFalse(sim.isWindowOpen());
        assertTrue(sim.verifyLeaf(leaves[0], _proof(0)));
        vm.expectRevert(Drop.NotYetUnlocked.selector);
        sim.claim(0, leaves[0], _proof(0));
        vm.expectRevert(Drop.NotYetUnlocked.selector);
        sim.claim(0, bytes32(0), emptyProof);
        _assertUnused(0);
        assertFalse(sim.isLeafUsed(leaves[0]));
    }

    function testClaimAtUnlockEmitsAndLeavesEthUntouched() public {
        _depositTo(sim, 1 ether);
        vm.warp(OPEN);
        assertTrue(sim.isWindowOpen());
        _assertUnused(0);
        assertFalse(sim.isLeafUsed(leaves[0]));
        bytes32[] memory proof = _proof(0);
        vm.expectEmit(true, true, true, true, address(sim));
        emit Drop.DropClaimed(4, 0, alice, leaves[0], OPEN);
        vm.prank(alice);
        sim.claim(0, leaves[0], proof);
        _assertClaim(0, alice, OPEN, 0);
        assertTrue(sim.isLeafUsed(leaves[0]));
        assertFalse(sim.isLeafUsed(leaves[1]));
        assertEq(address(sim).balance, 1 ether);
        assertEq(alice.balance, 0);
        assertEq(sim.totalSupply(), 0);
    }

    function testClaimAtLastSecondAndExpiryTakesPrecedenceOverDuplicate() public {
        vm.warp(CLOSE - 1);
        assertTrue(sim.isWindowOpen());
        vm.prank(bob);
        _claim(255, 7);
        _assertClaim(255, bob, CLOSE - 1, 7);

        vm.warp(CLOSE);
        assertFalse(sim.isWindowOpen());
        assertTrue(sim.verifyLeaf(leaves[6], _proof(6)));
        vm.expectRevert(Drop.DropExpired.selector);
        sim.claim(256, leaves[6], _proof(6));
        vm.expectRevert(Drop.DropExpired.selector);
        sim.claim(255, leaves[7], _proof(7));
        _assertUnused(256);
        assertFalse(sim.isLeafUsed(leaves[6]));
        _assertClaim(255, bob, CLOSE - 1, 7);
    }

    function testDuplicateIndexRevertsBeforeProofAndPreservesOriginalRecord() public {
        vm.warp(OPEN);
        vm.prank(alice);
        _claim(4, 3);

        vm.warp(OPEN + 1);
        // A different, valid and unused leaf cannot take a recorded index.
        vm.prank(alice);
        vm.expectRevert(Drop.AlreadyClaimed.selector);
        sim.claim(4, leaves[2], _proof(2));
        vm.prank(bob);
        vm.expectRevert(Drop.AlreadyClaimed.selector);
        sim.claim(4, bytes32(0), emptyProof);
        _assertClaim(4, alice, OPEN, 3);
        assertFalse(sim.isLeafUsed(leaves[2]));
    }

    /// @dev Finding 4a198220: the public root and zero siblings pass the raw verifier, but prove nothing.
    function testPublicRootWithNoSiblingsIsNotAClaim() public {
        assertTrue(drop.verifyLeaf(ROOT, emptyProof));
        assertTrue(sim.verifyLeaf(testRoot, emptyProof));
        uint256[5] memory indices = [uint256(0), 1, 255, 256, type(uint256).max];
        uint64[2] memory times = [OPEN, CLOSE - 1];
        for (uint256 t; t < times.length; ++t) {
            vm.warp(times[t]);
            for (uint256 i; i < indices.length; ++i) {
                vm.prank(mallory);
                vm.expectRevert(Drop.InvalidProof.selector);
                drop.claim(indices[i], ROOT, emptyProof);
                vm.prank(mallory);
                vm.expectRevert(Drop.InvalidProof.selector);
                sim.claim(indices[i], testRoot, emptyProof);
                assertFalse(drop.isClaimed(indices[i]));
                _assertUnused(indices[i]);
            }
        }
        assertFalse(drop.isLeafUsed(ROOT));
        assertFalse(sim.isLeafUsed(testRoot));
    }

    function testFuzz_NoSiblingsNeverClaims(uint256 index, bytes32 leaf, address caller, uint64 offset) public {
        vm.warp(OPEN + (offset % 1 days));
        vm.startPrank(caller);
        vm.expectRevert(Drop.InvalidProof.selector);
        drop.claim(index, leaf, emptyProof);
        vm.expectRevert(Drop.InvalidProof.selector);
        drop.claim(index, ROOT, emptyProof);
        vm.expectRevert(Drop.InvalidProof.selector);
        sim.claim(index, testRoot, emptyProof);
        vm.stopPrank();
        assertFalse(drop.isClaimed(index));
        _assertUnused(index);
    }

    function testFuzz_UnrelatedProofNeverClaimsOnPinnedRoot(uint256 index, bytes32 leaf, bytes32[] calldata proof)
        public
    {
        vm.assume(!drop.verifyLeaf(leaf, proof));
        vm.warp(OPEN);
        vm.expectRevert(Drop.InvalidProof.selector);
        drop.claim(index, leaf, proof);
        assertFalse(drop.isClaimed(index));
        assertFalse(drop.isLeafUsed(leaf));
    }

    function testInvalidProofsDoNotConsumeIndexOrLeaf() public {
        vm.warp(OPEN);
        bytes32[] memory proof = _proof(5);

        // A leaf outside the tree.
        bytes32 differentLeaf = leaves[5] ^ bytes32(uint256(1));
        assertFalse(sim.verifyLeaf(differentLeaf, proof));
        vm.expectRevert(Drop.InvalidProof.selector);
        sim.claim(77, differentLeaf, proof);

        // Another member's proof.
        vm.expectRevert(Drop.InvalidProof.selector);
        sim.claim(77, leaves[5], _proof(4));

        // One sibling short, and one too many.
        bytes32[] memory short = new bytes32[](2);
        (short[0], short[1]) = (proof[0], proof[1]);
        vm.expectRevert(Drop.InvalidProof.selector);
        sim.claim(77, leaves[5], short);
        bytes32[] memory long = new bytes32[](4);
        (long[0], long[1], long[2], long[3]) = (proof[0], proof[1], proof[2], differentLeaf);
        vm.expectRevert(Drop.InvalidProof.selector);
        sim.claim(77, leaves[5], long);

        // The fixture root as a leaf under a made-up sibling.
        bytes32[] memory one = new bytes32[](1);
        one[0] = differentLeaf;
        vm.expectRevert(Drop.InvalidProof.selector);
        sim.claim(77, testRoot, one);

        _assertUnused(77);
        assertFalse(sim.isLeafUsed(leaves[5]));
        assertFalse(sim.isLeafUsed(differentLeaf));
        assertFalse(sim.isLeafUsed(testRoot));

        _claim(77, 5);
        _assertClaim(77, address(this), OPEN, 5);
    }

    /// @dev Finding baf6ef29: one verified leaf records one claim, whatever the index or the sender.
    function testLeafRecordsOneClaimAcrossIndicesAndCallers() public {
        vm.warp(OPEN);
        vm.prank(alice);
        _claim(0, 0);

        bytes32[] memory proof = _proof(0);
        uint256[4] memory others = [uint256(1), 255, 256, type(uint256).max];
        address[3] memory callers = [alice, bob, mallory];
        for (uint256 i; i < others.length; ++i) {
            for (uint256 c; c < callers.length; ++c) {
                vm.prank(callers[c]);
                vm.expectRevert(Drop.AlreadyClaimed.selector);
                sim.claim(others[i], leaves[0], proof);
            }
            _assertUnused(others[i]);
        }

        // The holder of the next leaf is not displaced.
        vm.prank(bob);
        _claim(1, 1);
        _assertClaim(0, alice, OPEN, 0);
        _assertClaim(1, bob, OPEN, 1);
    }

    function testCopiedCalldataCannotRecordASecondClaim() public {
        vm.warp(OPEN);
        bytes memory callData = abi.encodeCall(Drop.claim, (3, leaves[3], _proof(3)));
        vm.prank(alice);
        (bool first,) = address(sim).call(callData);
        vm.prank(mallory);
        (bool second, bytes memory reason) = address(sim).call(callData);
        assertTrue(first);
        assertFalse(second);
        assertEq(bytes4(reason), Drop.AlreadyClaimed.selector);
        _assertClaim(3, alice, OPEN, 3);
    }

    function testEveryLeafClaimsOnceAtBitmapEdges() public {
        vm.warp(OPEN);
        uint256[LEAVES] memory indices = [uint256(0), 1, 254, 255, 256, 257, 511, type(uint256).max];
        for (uint256 i; i < LEAVES; ++i) {
            _assertUnused(indices[i]);
            vm.prank(i % 2 == 0 ? alice : bob);
            _claim(indices[i], i);
        }
        for (uint256 i; i < LEAVES; ++i) {
            _assertClaim(indices[i], i % 2 == 0 ? alice : bob, OPEN, i);
            assertTrue(sim.isLeafUsed(leaves[i]));
        }
        _assertUnused(2);
        _assertUnused(253);
        _assertUnused(258);
        _assertUnused(512);
        _assertUnused(type(uint256).max - 1);
    }

    function testFuzz_ClaimWithinWindowIsIsolated(uint256 index, address caller, uint64 offset, uint8 leafSeed) public {
        vm.assume(caller != address(0));
        uint256 first = leafSeed % LEAVES;
        uint256 second = (first + 1) % LEAVES;
        uint256 third = (first + 2) % LEAVES;
        uint64 when = OPEN + (offset % 1 days);
        vm.warp(when);
        assertTrue(sim.isWindowOpen());
        vm.prank(caller);
        _claim(index, first);
        // Change just the low bit, then just the bitmap word.
        _assertUnused(index ^ 1);
        _assertUnused(index ^ 256);
        _claim(index ^ 1, second);
        _claim(index ^ 256, third);
        vm.expectRevert(Drop.AlreadyClaimed.selector);
        sim.claim(index, leaves[(first + 3) % LEAVES], _proof((first + 3) % LEAVES));
        _assertClaim(index, caller, when, first);
        _assertClaim(index ^ 1, address(this), when, second);
        _assertClaim(index ^ 256, address(this), when, third);
    }

    function testFuzz_UsedLeafCannotClaimAgain(
        uint256 index,
        uint256 otherIndex,
        address caller,
        address otherCaller,
        uint8 leafSeed,
        uint64 offset,
        uint64 later
    ) public {
        uint256 leafNo = leafSeed % LEAVES;
        uint64 when = OPEN + (offset % 1 days);
        vm.warp(when);
        vm.prank(caller);
        _claim(index, leafNo);

        vm.warp(when + (later % (CLOSE - when)));
        bytes32[] memory proof = _proof(leafNo);
        vm.prank(otherCaller);
        vm.expectRevert(Drop.AlreadyClaimed.selector);
        sim.claim(otherIndex, leaves[leafNo], proof);
        _assertClaim(index, caller, when, leafNo);
        if (otherIndex != index) _assertUnused(otherIndex);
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
        _claim(10, 0);
        _depositTo(sim, 1 ether);
        vm.warp(CLOSE);
        vm.prank(OWNER);
        sim.sweepAfterExpiry(bob);

        vm.warp(CLOSE + 1 days);
        _depositTo(sim, 2 ether);
        vm.prank(OWNER);
        sim.sweepAfterExpiry(bob);
        assertEq(address(sim).balance, 0);
        assertEq(bob.balance, 3 ether);
        _assertClaim(10, alice, OPEN, 0);
        vm.expectRevert(Drop.DropExpired.selector);
        sim.claim(11, leaves[1], _proof(1));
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

    function _hashPair(bytes32 a, bytes32 b) private pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }

    function _proof(uint256 leafNo) private view returns (bytes32[] memory proof) {
        proof = new bytes32[](3);
        proof[0] = leaves[leafNo ^ 1];
        proof[1] = pairs[(leafNo >> 1) ^ 1];
        proof[2] = quads[(leafNo >> 2) ^ 1];
    }

    /// @dev Claims on the fixture instance as the pranked caller, if any.
    function _claim(uint256 index, uint256 leafNo) private {
        sim.claim(index, leaves[leafNo], _proof(leafNo));
    }

    /// @dev Replaces every occurrence of one 32-byte word in a copy of the code.
    function _swapWord(bytes memory code, bytes32 from, bytes32 to)
        private
        pure
        returns (bytes memory out, uint256 replaced)
    {
        out = bytes.concat(code);
        uint256 i;
        while (i + 32 <= out.length) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(add(out, 32), i))
            }
            if (word == from) {
                assembly ("memory-safe") {
                    mstore(add(add(out, 32), i), to)
                }
                ++replaced;
                i += 32;
            } else {
                ++i;
            }
        }
    }

    function _assertUnused(uint256 index) private view {
        assertFalse(sim.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = sim.claimRecord(index);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);
    }

    function _assertClaim(uint256 index, address expectedCaller, uint64 expectedTime, uint256 leafNo) private view {
        assertTrue(sim.isClaimed(index));
        (address claimant, bytes32 leaf, uint64 claimedAt) = sim.claimRecord(index);
        assertEq(claimant, expectedCaller);
        assertEq(leaf, leaves[leafNo]);
        assertEq(claimedAt, expectedTime);
    }

    function _deposit(uint256 amount) private {
        _depositTo(drop, amount);
    }

    function _depositTo(Drop target, uint256 amount) private {
        vm.deal(address(this), amount);
        (bool success,) = address(target).call{value: amount}("");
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
