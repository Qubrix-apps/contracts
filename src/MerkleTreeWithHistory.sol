// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IPoseidonT3} from "./interfaces/IPoseidon.sol";

/// Merkle tree incremental Poseidon(2), leaf kosong = 0, sama dengan `MerkleTree` di paket circuits (js/index.js).
/// Menyimpan riwayat root agar proof yang dibuat sedikit sebelum leaf baru masuk tetap valid.
abstract contract MerkleTreeWithHistory {
    uint256 public constant FIELD_SIZE =
        21888242871839275222246405745257275088548364400416034343698204186575808495617;
    uint32 public constant LEVELS = 20;
    /// 100 root ≈ 50 transact / ±17 open: proof tetap valid saat pool ramai (klien juga re-prove saat UnknownRoot)
    uint32 public constant ROOT_HISTORY_SIZE = 100;

    IPoseidonT3 public immutable poseidonT3;
    uint256[LEVELS] public zeros;
    uint256[LEVELS] public filledSubtrees;
    mapping(uint256 => uint256) public roots;
    uint32 public currentRootIndex;
    uint32 public nextIndex;

    error TreeFull();

    constructor(IPoseidonT3 _poseidonT3) {
        poseidonT3 = _poseidonT3;
        uint256 z = 0;
        for (uint32 i = 0; i < LEVELS; i++) {
            zeros[i] = z;
            filledSubtrees[i] = z;
            z = hashLeftRight(z, z);
        }
        roots[0] = z;
    }

    function hashLeftRight(uint256 left, uint256 right) public view returns (uint256) {
        return poseidonT3.hash([left, right]);
    }

    function _insert(uint256 leaf) internal returns (uint32 index) {
        index = nextIndex;
        if (index == uint32(2) ** LEVELS) revert TreeFull();
        uint32 idx = index;
        uint256 cur = leaf;
        for (uint32 i = 0; i < LEVELS; i++) {
            uint256 left;
            uint256 right;
            if (idx % 2 == 0) {
                left = cur;
                right = zeros[i];
                filledSubtrees[i] = cur;
            } else {
                left = filledSubtrees[i];
                right = cur;
            }
            cur = hashLeftRight(left, right);
            idx /= 2;
        }
        uint32 next = (currentRootIndex + 1) % ROOT_HISTORY_SIZE;
        currentRootIndex = next;
        roots[next] = cur;
        nextIndex = index + 1;
    }

    function isKnownRoot(uint256 root) public view returns (bool) {
        if (root == 0) return false;
        uint32 i = currentRootIndex;
        do {
            if (roots[i] == root) return true;
            i = i == 0 ? ROOT_HISTORY_SIZE - 1 : i - 1;
        } while (i != currentRootIndex);
        return false;
    }

    function getLastRoot() public view returns (uint256) {
        return roots[currentRootIndex];
    }
}
