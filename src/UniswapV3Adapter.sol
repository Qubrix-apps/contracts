// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {INonfungiblePositionManager as NPM} from "./interfaces/INonfungiblePositionManager.sol";
import {ISwapRouter} from "./interfaces/ISwapRouter.sol";

/// Pembungkus NonfungiblePositionManager + SwapRouter Uniswap V3 untuk banyak pool.
/// NFT posisi selalu dimiliki kontrak ini.
abstract contract UniswapV3Adapter {
    using SafeERC20 for IERC20;

    struct PoolKey {
        address token0;
        address token1;
        uint24 fee;
    }

    NPM public immutable positionManager;
    ISwapRouter public immutable swapRouter;

    error InvalidPath();

    constructor(NPM _npm, ISwapRouter _router) {
        positionManager = _npm;
        swapRouter = _router;
    }

    function _approveBoth(PoolKey memory k, uint256 a0, uint256 a1) private {
        IERC20(k.token0).forceApprove(address(positionManager), a0);
        IERC20(k.token1).forceApprove(address(positionManager), a1);
    }

    function _mint(
        PoolKey memory k,
        int24 tickLower,
        int24 tickUpper,
        uint256 a0,
        uint256 a1,
        uint256 min0,
        uint256 min1,
        uint256 deadline
    ) internal returns (uint256 tokenId, uint256 used0, uint256 used1) {
        _approveBoth(k, a0, a1);
        (tokenId,, used0, used1) = positionManager.mint(
            NPM.MintParams(k.token0, k.token1, k.fee, tickLower, tickUpper, a0, a1, min0, min1, address(this), deadline)
        );
        _approveBoth(k, 0, 0);
    }

    function _increase(PoolKey memory k, uint256 tokenId, uint256 a0, uint256 a1, uint256 min0, uint256 min1, uint256 deadline)
        internal
        returns (uint256 used0, uint256 used1)
    {
        _approveBoth(k, a0, a1);
        (, used0, used1) =
            positionManager.increaseLiquidity(NPM.IncreaseLiquidityParams(tokenId, a0, a1, min0, min1, deadline));
        _approveBoth(k, 0, 0);
    }

    function _decrease(uint256 tokenId, uint128 liquidity, uint256 min0, uint256 min1, uint256 deadline)
        internal
        returns (uint256 principal0, uint256 principal1)
    {
        if (liquidity == 0) return (0, 0);
        (principal0, principal1) =
            positionManager.decreaseLiquidity(NPM.DecreaseLiquidityParams(tokenId, liquidity, min0, min1, deadline));
    }

    function _collect(uint256 tokenId) internal returns (uint256 amount0, uint256 amount1) {
        (amount0, amount1) =
            positionManager.collect(NPM.CollectParams(tokenId, address(this), type(uint128).max, type(uint128).max));
    }

    function _burn(uint256 tokenId) internal {
        positionManager.burn(tokenId);
    }

    /// Tukar `amountIn` tokenIn -> tokenOut lewat path Uniswap V3 (token|fee|token|...).
    /// Ujung path wajib tokenIn dan tokenOut, jadi pemanggil tidak bisa membelokkan dana ke token lain.
    function _swap(bytes memory path, address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut)
        internal
        returns (uint256 out)
    {
        if (amountIn == 0) return 0;
        uint256 n = path.length;
        if (n < 43 || (n - 20) % 23 != 0) revert InvalidPath();
        address first;
        address last;
        assembly {
            first := shr(96, mload(add(path, 32)))
            last := shr(96, mload(add(path, add(32, sub(n, 20)))))
        }
        if (first != tokenIn || last != tokenOut) revert InvalidPath();
        IERC20(tokenIn).forceApprove(address(swapRouter), amountIn);
        out = swapRouter.exactInput(ISwapRouter.ExactInputParams(path, address(this), amountIn, minOut));
        IERC20(tokenIn).forceApprove(address(swapRouter), 0);
    }
}
