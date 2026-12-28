// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {StdConstants} from "forge-std/StdConstants.sol";
import {TimeLockMerkleDropH04 as Drop} from "../../src/TimeLockMerkleDropH04.sol";
import {ROOT} from "./DropSpec.sol";

/// @notice A nine-leaf sorted-pair tree, and the built vault runtime with this tree's root in place of the pinned one.
/// @dev No leaf or proof for the pinned root is known, so only a copy can take a genuine claim. Eight leaves sit in
///      a full subtree and have four siblings. The ninth is paired with that subtree and has one, the shortest proof
///      a claim may use. The hashing is written out here so OpenZeppelin does not check itself.
library MerkleFixture {
    uint256 internal constant LEAVES = 9;
    uint256 private constant FULL = 8;

    function leaf(uint256 i) internal pure returns (bytes32) {
        require(i < LEAVES, "no such leaf");
        return keccak256(abi.encode("TLMD04 property fixture leaf", i));
    }

    function root() internal pure returns (bytes32) {
        return _pair(_nodes()[1], leaf(FULL));
    }

    function proof(uint256 i) internal pure returns (bytes32[] memory siblings) {
        require(i < LEAVES, "no such leaf");
        bytes32[2 * FULL] memory nodes = _nodes();
        if (i == FULL) {
            siblings = new bytes32[](1);
            siblings[0] = nodes[1];
            return siblings;
        }
        siblings = new bytes32[](4);
        uint256 node = FULL + i;
        for (uint256 level; level < 3; ++level) {
            siblings[level] = nodes[node ^ 1];
            node /= 2;
        }
        siblings[3] = leaf(FULL);
    }

    /// @dev Etches over a constructed instance, so the storage its constructor wrote is kept.
    function deploy() internal returns (Drop vault) {
        vault = new Drop();
        bytes memory code = address(vault).code;
        bytes32 replacement = root();
        uint256 replaced;
        for (uint256 i; i + 32 <= code.length; ++i) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(add(code, 32), i))
            }
            if (word != ROOT) continue;
            assembly ("memory-safe") {
                mstore(add(add(code, 32), i), replacement)
            }
            ++replaced;
        }
        require(replaced != 0, "pinned root not found in the runtime");
        StdConstants.VM.etch(address(vault), code);
        require(vault.MERKLE_ROOT() == replacement, "root not replaced");
    }

    /// @dev Heap order: node 1 is the subtree root and nodes 8 to 15 are its leaves.
    function _nodes() private pure returns (bytes32[2 * FULL] memory nodes) {
        for (uint256 i; i < FULL; ++i) {
            nodes[FULL + i] = leaf(i);
        }
        for (uint256 i = FULL - 1; i > 0; --i) {
            nodes[i] = _pair(nodes[2 * i], nodes[2 * i + 1]);
        }
    }

    function _pair(bytes32 a, bytes32 b) private pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }
}
