// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {BitMaps} from "@openzeppelin/contracts/utils/structs/BitMaps.sol";

/// @notice Hour 04 of the cee.wtf Secret Santa drop. Claims record participation and pay nothing.
/// @dev The supplied leaf is opaque. Each leaf records one claim, but verification does not bind it to an
/// index or caller.
contract TimeLockMerkleDropH04 is ReentrancyGuard {
    using BitMaps for BitMaps.BitMap;

    uint8 public constant DROP_HOUR = 4;
    uint64 public constant UNLOCK_AT = 1_798_664_400;
    uint64 public constant EXPIRES_AT = 1_798_750_800;
    bytes32 public constant MERKLE_ROOT = 0xa60e6c46735eff088421362b7d444a61f60137f376ed539c892e4377558a168a;

    struct Claim {
        address claimant;
        uint64 claimedAt;
        bytes32 leaf;
    }

    BitMaps.BitMap private _claimed;
    mapping(uint256 index => Claim) private _records;
    mapping(bytes32 leaf => bool) private _leafUsed;

    error NotYetUnlocked();
    error DropExpired();
    error AlreadyClaimed();
    error InvalidProof();
    error NotOwner();
    error NotExpired();
    error InvalidRecipient();
    error SweepFailed();

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );
    event Swept(address indexed to, uint256 amount);

    /// @dev Deployment is independent of the time and the deploying factory.
    constructor() {}

    receive() external payable {}

    /// @notice The launch owner can only sweep native ETH after expiry.
    function owner() public pure returns (address) {
        return 0x293a101C65A367263141E0F354f1c6fCD190CEf3;
    }

    function symbol() external pure returns (string memory) {
        return "TLMD04";
    }

    function totalSupply() external pure returns (uint256) {
        return 0;
    }

    function isWindowOpen() external view returns (bool) {
        return block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT;
    }

    function isClaimed(uint256 index) public view returns (bool) {
        return _claimed.get(index);
    }

    /// @notice Whether this leaf has already recorded its one claim.
    function isLeafUsed(bytes32 leaf) public view returns (bool) {
        return _leafUsed[leaf];
    }

    function claimRecord(uint256 index) external view returns (address claimant, bytes32 leaf, uint64 claimedAt) {
        Claim storage record = _records[index];
        return (record.claimant, record.leaf, record.claimedAt);
    }

    /// @dev As with any raw MerkleProof.verify call, the root itself verifies with an empty proof.
    /// claim() does not accept that input: it requires at least one sibling.
    function verifyLeaf(bytes32 leaf, bytes32[] calldata proof) public pure returns (bool) {
        return MerkleProof.verify(proof, MERKLE_ROOT, leaf);
    }

    /// @notice The first successful caller for each index is recorded permanently, once per leaf.
    /// @dev A zero-length proof only passes for the public root, so it proves no membership and is rejected.
    function claim(uint256 index, bytes32 leaf, bytes32[] calldata proof) external {
        if (block.timestamp < UNLOCK_AT) revert NotYetUnlocked();
        if (block.timestamp >= EXPIRES_AT) revert DropExpired();
        if (isClaimed(index) || isLeafUsed(leaf)) revert AlreadyClaimed();
        if (proof.length == 0 || !verifyLeaf(leaf, proof)) revert InvalidProof();

        // The expiry check bounds the timestamp below EXPIRES_AT, a uint64.
        uint64 claimedAt = uint64(block.timestamp);
        _claimed.set(index);
        _leafUsed[leaf] = true;
        _records[index] = Claim({claimant: msg.sender, claimedAt: claimedAt, leaf: leaf});
        emit DropClaimed(DROP_HOUR, index, msg.sender, leaf, claimedAt);
    }

    /// @notice Send the full native balance to the chosen recipient, if there is anything to sweep.
    function sweepAfterExpiry(address payable to) external nonReentrant {
        if (msg.sender != owner()) revert NotOwner();
        if (block.timestamp < EXPIRES_AT) revert NotExpired();
        if (to == address(0) || to == address(this)) revert InvalidRecipient();

        uint256 amount = address(this).balance;
        if (amount == 0) return;

        emit Swept(to, amount);
        (bool success,) = to.call{value: amount}("");
        if (!success) revert SweepFailed();
    }
}
