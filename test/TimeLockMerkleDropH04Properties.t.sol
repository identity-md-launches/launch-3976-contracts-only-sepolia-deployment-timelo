// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {TimeLockMerkleDropH04 as Drop} from "../src/TimeLockMerkleDropH04.sol";
import {OPEN, CLOSE, ROOT, OWNER} from "./helpers/DropSpec.sol";
import {MerkleFixture} from "./helpers/MerkleFixture.sol";
import {WalletGas} from "./helpers/WalletGas.sol";

contract SweepReceiver {
    uint256 public received;
    event Payment(address indexed sender, uint256 amount);

    receive() external payable {
        received += msg.value;
        emit Payment(msg.sender, msg.value);
    }
}

contract TimeLockMerkleDropH04PropertiesTest is WalletGas {
    // The launch bytecode with the pinned root.
    Drop private drop;
    // The same runtime with only the root constant replaced, so genuine proofs can be claimed.
    Drop private sim;
    address payable private user;

    function setUp() public {
        vm.chainId(11_155_111);
        vm.warp(0);
        drop = new Drop();
        sim = MerkleFixture.deploy();
        user = payable(makeAddr("participant"));
    }

    function test_OneWeiAndClaimsAcrossBothDeadlines() public {
        (bool funded,) = address(sim).call{value: 1 wei}("");
        assertTrue(funded);
        uint256 index = type(uint256).max;
        vm.warp(OPEN - 1);
        vm.expectRevert(Drop.NotYetUnlocked.selector);
        sim.claim(index, MerkleFixture.leaf(0), MerkleFixture.proof(0));
        assertFalse(sim.isClaimed(index));

        vm.warp(OPEN);
        _claimAndCheckLog(index, user, 0, OPEN);
        vm.warp(CLOSE - 1);
        vm.expectRevert(Drop.AlreadyClaimed.selector);
        sim.claim(index, MerkleFixture.leaf(1), MerkleFixture.proof(1));
        _claimAndCheckLog(index - 1, address(this), 1, CLOSE - 1);
        vm.prank(OWNER);
        vm.expectRevert(Drop.NotExpired.selector);
        sim.sweepAfterExpiry(user);
        assertEq(address(sim).balance, 1 wei);

        vm.warp(CLOSE);
        vm.expectRevert(Drop.DropExpired.selector);
        sim.claim(index - 2, MerkleFixture.leaf(2), MerkleFixture.proof(2));
        // A call forwarded by a non-owner must fail even if the owner originated it.
        vm.prank(user, OWNER);
        vm.expectRevert(Drop.NotOwner.selector);
        sim.sweepAfterExpiry(user);
        vm.prank(OWNER, user);
        sim.sweepAfterExpiry(user);
        assertEq(user.balance, 1 wei);
        assertEq(address(sim).balance, 0);
        (address claimant, bytes32 leaf, uint64 claimedAt) = sim.claimRecord(index);
        assertEq(claimant, user);
        assertEq(leaf, MerkleFixture.leaf(0));
        assertEq(claimedAt, OPEN);
    }

    function test_EveryProofLengthClaimsAtBothEndsOfTheWindow() public {
        assertEq(MerkleFixture.proof(0).length, 4);
        assertEq(MerkleFixture.proof(8).length, 1);
        uint64[2] memory times = [OPEN, CLOSE - 1];
        uint256 start = vm.snapshotState();
        for (uint256 t; t < times.length; ++t) {
            vm.warp(times[t]);
            for (uint256 i; i < MerkleFixture.LEAVES; ++i) {
                assertTrue(sim.verifyLeaf(MerkleFixture.leaf(i), MerkleFixture.proof(i)));
                assertFalse(drop.verifyLeaf(MerkleFixture.leaf(i), MerkleFixture.proof(i)));
                _claimAndCheckLog(i, user, i, times[t]);
            }
            vm.revertToState(start);
        }
    }

    function test_DeploymentAfterUint64RolloverCannotReopenClaims() public {
        // Truncating the timestamp before checking the window would give OPEN.
        vm.warp((uint256(1) << 64) + OPEN);
        Drop late = MerkleFixture.deploy();
        assertFalse(late.isWindowOpen());
        vm.expectRevert(Drop.DropExpired.selector);
        late.claim(0, MerkleFixture.leaf(0), MerkleFixture.proof(0));
        assertFalse(late.isClaimed(0));
    }

    function test_OwnerCannotPauseMintUpgradeOrChangeTheRoot() public {
        vm.warp(OPEN);
        _expectMissing(abi.encodeWithSignature("pause()"));
        _expectMissing(abi.encodeWithSignature("mint(address,uint256)", user, 1));
        _expectMissing(abi.encodeWithSignature("upgradeToAndCall(address,bytes)", address(new Drop()), bytes("")));
        _expectMissing(abi.encodeWithSignature("transferOwnership(address)", user));
        _expectMissing(abi.encodeWithSignature("setMerkleRoot(bytes32)", bytes32(uint256(1))));
        assertEq(drop.owner(), OWNER);
        assertEq(drop.MERKLE_ROOT(), ROOT);
        assertEq(drop.totalSupply(), 0);
        _claimAndCheckLog(0, user, 0, OPEN);
    }

    function _expectMissing(bytes memory data) private {
        Drop[2] memory vaults = [drop, sim];
        for (uint256 i; i < vaults.length; ++i) {
            vm.prank(OWNER);
            (bool ok, bytes memory returned) = address(vaults[i]).call(data);
            assertFalse(ok, "unexpected privileged entry point");
            assertEq(returned.length, 0, "expected unknown selector");
        }
    }

    function test_ClaimFlagsShareOneStorageWordUntilIndex256() public {
        vm.warp(OPEN);
        // Discover the word via the getter so the test is independent of the mapping's slot.
        bytes32 first = _flagSlot(0);
        assertEq(_flagSlot(255), first);
        bytes32 second = _flagSlot(256);
        assertNotEq(first, second);

        _claim(255, 0);
        _claim(0, 1);
        _claim(1, 2);
        _claim(256, 3);
        assertEq(uint256(vm.load(address(sim), first)), (uint256(1) << 255) | 3);
        assertEq(uint256(vm.load(address(sim), second)), 1);
    }

    function _flagSlot(uint256 index) private returns (bytes32) {
        vm.record();
        assertFalse(sim.isClaimed(index));
        (bytes32[] memory reads,) = vm.accesses(address(sim));
        assertEq(reads.length, 1);
        return reads[0];
    }

    /// forge-config: default.fuzz.runs = 512
    function testFuzz_ProofResultAndClaimAgreeWithOpenZeppelin(
        uint256 index,
        uint64 timestamp,
        bytes32 leaf,
        bytes32[] calldata proof,
        bool useRoot,
        uint256 leafSeed
    ) public {
        uint64 when = uint64(bound(timestamp, OPEN, CLOSE - 1));
        vm.warp(when);
        // Also challenge the verifier with the correct root plus arbitrary extra siblings.
        assertEq(drop.verifyLeaf(leaf, proof), MerkleProof.verifyCalldata(proof, ROOT, leaf));
        assertEq(drop.verifyLeaf(ROOT, proof), MerkleProof.verifyCalldata(proof, ROOT, ROOT));
        if (useRoot) leaf = MerkleFixture.root();
        assertEq(sim.verifyLeaf(leaf, proof), MerkleProof.verifyCalldata(proof, MerkleFixture.root(), leaf));

        // Arbitrary siblings never reach the root. No siblings reach it only from the root, which is not a claim.
        _expectInvalidProof(index, leaf, proof);
        // The failed attempt consumed nothing.
        _claimAndCheckLog(index, user, bound(leafSeed, 0, MerkleFixture.LEAVES - 1), when);
    }

    /// forge-config: default.fuzz.runs = 512
    function testFuzz_OneChangedWordInvalidatesAGenuineProof(
        uint256 index,
        uint64 timestamp,
        uint256 leafSeed,
        uint256 siblingSeed,
        uint256 otherSeed,
        uint256 change
    ) public {
        uint64 when = uint64(bound(timestamp, OPEN, CLOSE - 1));
        vm.warp(when);
        uint256 leafNo = bound(leafSeed, 0, MerkleFixture.LEAVES - 1);
        bytes32 leaf = MerkleFixture.leaf(leafNo);
        bytes32 mask = bytes32(bound(change, 1, type(uint256).max));

        bytes32[] memory altered = MerkleFixture.proof(leafNo);
        altered[siblingSeed % altered.length] ^= mask;
        _expectInvalidProof(index, leaf, altered);

        // The genuine siblings with an altered leaf, then with another member's leaf.
        bytes32[] memory proof = MerkleFixture.proof(leafNo);
        _expectInvalidProof(index, leaf ^ mask, proof);
        uint256 otherNo = (leafNo + bound(otherSeed, 1, MerkleFixture.LEAVES - 1)) % MerkleFixture.LEAVES;
        _expectInvalidProof(index, MerkleFixture.leaf(otherNo), proof);

        // The same siblings in another order, where there is more than one.
        if (proof.length > 1) {
            (proof[0], proof[1]) = (proof[1], proof[0]);
            _expectInvalidProof(index, leaf, proof);
        }

        // None of the failures used the index or either leaf.
        _claimAndCheckLog(index, user, leafNo, when);
        _claimAndCheckLog(index ^ 1, address(this), otherNo, when);
    }

    function _expectInvalidProof(uint256 index, bytes32 leaf, bytes32[] memory proof) private {
        vm.prank(user);
        vm.expectRevert(Drop.InvalidProof.selector);
        sim.claim(index, leaf, proof);
        assertFalse(sim.isClaimed(index));
        assertFalse(sim.isLeafUsed(leaf));
        (address claimant, bytes32 stored, uint64 claimedAt) = sim.claimRecord(index);
        assertEq(claimant, address(0));
        assertEq(stored, bytes32(0));
        assertEq(claimedAt, 0);
    }

    function _claim(uint256 index, uint256 leafNo) private {
        sim.claim(index, MerkleFixture.leaf(leafNo), MerkleFixture.proof(leafNo));
    }

    function _claimAndCheckLog(uint256 index, address sender, uint256 leafNo, uint64 when) private {
        bytes32 leaf = MerkleFixture.leaf(leafNo);
        vm.recordLogs();
        vm.prank(sender);
        _claim(index, leafNo);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].emitter, address(sim));
        assertEq(logs[0].topics.length, 4);
        assertEq(logs[0].topics[0], keccak256("DropClaimed(uint8,uint256,address,bytes32,uint64)"));
        assertEq(logs[0].topics[1], bytes32(uint256(4)));
        assertEq(logs[0].topics[2], bytes32(index));
        assertEq(logs[0].topics[3], bytes32(uint256(uint160(sender))));
        assertEq(logs[0].data, abi.encode(leaf, when));
        assertTrue(sim.isClaimed(index));
        assertTrue(sim.isLeafUsed(leaf));
        (address claimant, bytes32 stored, uint64 claimedAt) = sim.claimRecord(index);
        assertEq(claimant, sender);
        assertEq(stored, leaf);
        assertEq(claimedAt, when);
    }

    function test_ClaimAndSweepRejectAttachedEther() public {
        vm.warp(OPEN);
        bytes memory data = abi.encodeCall(sim.claim, (1, MerkleFixture.leaf(0), MerkleFixture.proof(0)));
        (bool ok,) = address(sim).call{value: 1 wei}(data);
        assertFalse(ok);
        assertFalse(sim.isClaimed(1));
        assertEq(address(sim).balance, 0);
        // The attached wei was the only reason to refuse it.
        (ok,) = address(sim).call(data);
        assertTrue(ok);

        vm.warp(CLOSE);
        vm.deal(OWNER, 1 wei);
        vm.prank(OWNER);
        (ok,) = address(sim).call{value: 1 wei}(abi.encodeCall(sim.sweepAfterExpiry, (user)));
        assertFalse(ok);
        assertEq(OWNER.balance, 1 wei);
        assertEq(user.balance, 0);
        assertEq(address(sim).balance, 0);
    }

    function test_EmptySweepStillChecksTimeAndOwnerAndEmitsNothing() public {
        vm.warp(CLOSE - 1);
        vm.prank(OWNER);
        vm.expectRevert(Drop.NotExpired.selector);
        drop.sweepAfterExpiry(user);

        vm.warp(CLOSE);
        vm.prank(user);
        vm.expectRevert(Drop.NotOwner.selector);
        drop.sweepAfterExpiry(user);

        vm.recordLogs();
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(address(this)));
        assertEq(vm.getRecordedLogs().length, 0);
    }

    function test_WalletGasClaimAndFundedSweepToContract() public {
        SweepReceiver recipient = new SweepReceiver();
        vm.deal(user, 1 ether);
        vm.prank(user);
        (bool ok,) = address(sim).call{value: 1 ether}("");
        assertTrue(ok);
        vm.warp(OPEN);
        bytes memory data = abi.encodeCall(sim.claim, (255, MerkleFixture.leaf(0), MerkleFixture.proof(0)));
        assertSameAtWalletGas(user, address(sim), data);
        assertFalse(sim.isClaimed(255));
        vm.prank(user);
        _claim(255, 0);

        vm.warp(CLOSE);
        // The recipient also emits a log, so a skipped callback changes the comparison.
        address payable to = payable(address(recipient));
        assertSameAtWalletGas(OWNER, address(sim), abi.encodeCall(sim.sweepAfterExpiry, (to)));
        assertEq(address(sim).balance, 1 ether);
        assertEq(recipient.received(), 0);
        vm.prank(OWNER);
        sim.sweepAfterExpiry(to);
        assertEq(recipient.received(), 1 ether);
        assertEq(to.balance, 1 ether);
        assertEq(address(sim).balance, 0);
    }
}
