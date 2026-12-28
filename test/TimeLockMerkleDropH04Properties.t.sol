// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {TimeLockMerkleDropH04 as Drop} from "../src/TimeLockMerkleDropH04.sol";
import {OPEN, CLOSE, ROOT, OWNER} from "./helpers/DropSpec.sol";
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
    Drop private drop;
    address payable private user;
    bytes32[] private empty;

    function setUp() public {
        vm.chainId(11_155_111);
        vm.warp(0);
        drop = new Drop();
        user = payable(makeAddr("participant"));
    }

    function test_OneWeiAndClaimsAcrossBothDeadlines() public {
        (bool funded,) = address(drop).call{value: 1 wei}("");
        assertTrue(funded);
        uint256 index = type(uint256).max;
        vm.warp(OPEN - 1);
        vm.expectRevert(Drop.NotYetUnlocked.selector);
        drop.claim(index, ROOT, empty);
        assertFalse(drop.isClaimed(index));

        vm.warp(OPEN);
        _claimAndCheckLog(index, user, ROOT, empty, OPEN);
        vm.warp(CLOSE - 1);
        vm.expectRevert(Drop.AlreadyClaimed.selector);
        drop.claim(index, ROOT, empty);
        _claimAndCheckLog(index - 1, address(this), ROOT, empty, CLOSE - 1);
        vm.prank(OWNER);
        vm.expectRevert(Drop.NotExpired.selector);
        drop.sweepAfterExpiry(user);
        assertEq(address(drop).balance, 1 wei);

        vm.warp(CLOSE);
        vm.expectRevert(Drop.DropExpired.selector);
        drop.claim(index - 2, ROOT, empty);
        // A call forwarded by a non-owner must fail even if the owner originated it.
        vm.prank(user, OWNER);
        vm.expectRevert(Drop.NotOwner.selector);
        drop.sweepAfterExpiry(user);
        vm.prank(OWNER, user);
        drop.sweepAfterExpiry(user);
        assertEq(user.balance, 1 wei);
        assertEq(address(drop).balance, 0);
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, user);
        assertEq(leaf, ROOT);
        assertEq(claimedAt, OPEN);
    }

    function test_DeploymentAfterUint64RolloverCannotReopenClaims() public {
        // Truncating the timestamp before checking the window would give OPEN.
        vm.warp((uint256(1) << 64) + OPEN);
        Drop late = new Drop();
        assertFalse(late.isWindowOpen());
        vm.expectRevert(Drop.DropExpired.selector);
        late.claim(0, ROOT, empty);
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
        vm.prank(user);
        drop.claim(0, ROOT, empty);
        assertTrue(drop.isClaimed(0));
    }

    function _expectMissing(bytes memory data) private {
        vm.prank(OWNER);
        (bool ok, bytes memory returned) = address(drop).call(data);
        assertFalse(ok, "unexpected privileged entry point");
        assertEq(returned.length, 0, "expected unknown selector");
    }

    function test_ClaimFlagsShareOneStorageWordUntilIndex256() public {
        vm.warp(OPEN);
        // Discover the word via the getter so the test is independent of the mapping's slot.
        bytes32 first = _flagSlot(0);
        assertEq(_flagSlot(255), first);
        bytes32 second = _flagSlot(256);
        assertNotEq(first, second);

        drop.claim(255, ROOT, empty);
        drop.claim(0, ROOT, empty);
        drop.claim(1, ROOT, empty);
        drop.claim(256, ROOT, empty);
        assertEq(uint256(vm.load(address(drop), first)), (uint256(1) << 255) | 3);
        assertEq(uint256(vm.load(address(drop), second)), 1);
    }

    function _flagSlot(uint256 index) private returns (bytes32) {
        vm.record();
        assertFalse(drop.isClaimed(index));
        (bytes32[] memory reads,) = vm.accesses(address(drop));
        assertEq(reads.length, 1);
        return reads[0];
    }

    /// forge-config: default.fuzz.runs = 512
    function testFuzz_ProofResultAndClaimAgreeWithOpenZeppelin(
        uint256 index,
        uint64 timestamp,
        bytes32 leaf,
        bytes32[] calldata proof,
        bool useRoot
    ) public {
        uint64 when = uint64(bound(timestamp, OPEN, CLOSE - 1));
        vm.warp(when);
        // Also challenge the verifier with the correct root plus arbitrary extra siblings.
        if (useRoot) leaf = ROOT;
        bool valid = MerkleProof.verifyCalldata(proof, ROOT, leaf);
        assertEq(drop.verifyLeaf(leaf, proof), valid);
        if (valid) {
            _claimAndCheckLog(index, user, leaf, proof, when);
        } else {
            vm.prank(user);
            vm.expectRevert(Drop.InvalidProof.selector);
            drop.claim(index, leaf, proof);
            assertFalse(drop.isClaimed(index));
            (address claimant, bytes32 stored, uint64 claimedAt) = drop.claimRecord(index);
            assertEq(claimant, address(0));
            assertEq(stored, bytes32(0));
            assertEq(claimedAt, 0);
            // An empty path leaves the raw leaf unchanged, so the root is a valid retry.
            _claimAndCheckLog(index, user, ROOT, empty, when);
        }
    }

    function _claimAndCheckLog(uint256 index, address sender, bytes32 leaf, bytes32[] memory proof, uint64 when)
        private
    {
        vm.recordLogs();
        vm.prank(sender);
        drop.claim(index, leaf, proof);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].emitter, address(drop));
        assertEq(logs[0].topics.length, 4);
        assertEq(logs[0].topics[0], keccak256("DropClaimed(uint8,uint256,address,bytes32,uint64)"));
        assertEq(logs[0].topics[1], bytes32(uint256(4)));
        assertEq(logs[0].topics[2], bytes32(index));
        assertEq(logs[0].topics[3], bytes32(uint256(uint160(sender))));
        assertEq(logs[0].data, abi.encode(leaf, when));
        assertTrue(drop.isClaimed(index));
        (address claimant, bytes32 stored, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, sender);
        assertEq(stored, leaf);
        assertEq(claimedAt, when);
    }

    function test_ClaimAndSweepRejectAttachedEther() public {
        vm.warp(OPEN);
        (bool ok,) = address(drop).call{value: 1 wei}(abi.encodeCall(drop.claim, (1, ROOT, empty)));
        assertFalse(ok);
        assertFalse(drop.isClaimed(1));
        assertEq(address(drop).balance, 0);

        vm.warp(CLOSE);
        vm.deal(OWNER, 1 wei);
        vm.prank(OWNER);
        (ok,) = address(drop).call{value: 1 wei}(abi.encodeCall(drop.sweepAfterExpiry, (user)));
        assertFalse(ok);
        assertEq(OWNER.balance, 1 wei);
        assertEq(user.balance, 0);
        assertEq(address(drop).balance, 0);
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
        (bool ok,) = address(drop).call{value: 1 ether}("");
        assertTrue(ok);
        vm.warp(OPEN);
        assertSameAtWalletGas(user, address(drop), abi.encodeCall(drop.claim, (255, ROOT, empty)));
        assertFalse(drop.isClaimed(255));
        vm.prank(user);
        drop.claim(255, ROOT, empty);

        vm.warp(CLOSE);
        // The recipient also emits a log, so a skipped callback changes the comparison.
        address payable to = payable(address(recipient));
        assertSameAtWalletGas(OWNER, address(drop), abi.encodeCall(drop.sweepAfterExpiry, (to)));
        assertEq(address(drop).balance, 1 ether);
        assertEq(recipient.received(), 0);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(to);
        assertEq(recipient.received(), 1 ether);
        assertEq(to.balance, 1 ether);
        assertEq(address(drop).balance, 0);
    }
}
