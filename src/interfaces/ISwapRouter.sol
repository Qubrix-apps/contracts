// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// Subset Uniswap SwapRouter02 (tanpa deadline; deadline dicek ShieldedPool).
interface ISwapRouter {
    struct ExactInputParams {
        bytes path;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
    }

    function exactInput(ExactInputParams calldata params) external payable returns (uint256 amountOut);
}
