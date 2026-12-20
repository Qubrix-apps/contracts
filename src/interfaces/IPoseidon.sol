// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// Library poseidon-solidity yang di-deploy (bytecode resmi, alamat deterministik via CREATE2 proxy).
/// Fungsi `hash` bersifat pure sehingga aman dipanggil dengan CALL biasa.
interface IPoseidonT3 {
    function hash(uint256[2] memory) external pure returns (uint256);
}

interface IPoseidonT4 {
    function hash(uint256[3] memory) external pure returns (uint256);
}
