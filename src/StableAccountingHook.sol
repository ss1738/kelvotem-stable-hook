// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Owned} from "solmate/src/auth/Owned.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BaseHook} from "@uniswap/v4-hooks/base/BaseHook.sol";

/// Takes a fixed fee, in basis points, of the unspecified currency on every swap and
/// holds it in this contract for the owner to withdraw. The owner can also set, per
/// pool, a reference price and a maximum price deviation. While the pool price is
/// outside that band every swap reverts, including swaps that would move it back.
/// Pools must be ERC-20 pairs: a native-currency pool reverts on the fee transfer.
contract StableAccountingHook is BaseHook, Owned {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using CurrencyLibrary for Currency;

    uint256 public constant MAX_FEE_BIPS = 100;
    uint256 internal constant BIPS = 10_000;

    /// A zero `maxDeviationBips` disables the breaker for the pool.
    struct Band {
        uint160 referenceSqrtPriceX96;
        uint32 maxDeviationBips;
    }

    uint256 public immutable feeBips;
    mapping(PoolId => Band) public bands;

    event FeeCollected(PoolId indexed poolId, Currency indexed currency, uint256 amount);
    event BandSet(PoolId indexed poolId, uint160 referenceSqrtPriceX96, uint32 maxDeviationBips);
    event FeesWithdrawn(Currency indexed currency, address indexed to, uint256 amount);

    error FeeTooHigh();
    error InvalidBand();
    error ZeroAddress();
    error DeviationExceeded();

    constructor(IPoolManager manager, address owner_, uint256 feeBips_) BaseHook(manager) Owned(owner_) {
        if (feeBips_ > MAX_FEE_BIPS) revert FeeTooHigh();
        feeBips = feeBips_;
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory p) {
        p.beforeSwap = true;
        p.afterSwap = true;
        p.afterSwapReturnDelta = true;
    }

    /// Sets the reference sqrt price and the largest allowed price deviation, in basis
    /// points of price, for a pool that uses this hook. Zero deviation disables the check.
    function setBand(PoolKey calldata key, uint160 referenceSqrtPriceX96, uint32 maxDeviationBips) external onlyOwner {
        if (address(key.hooks) != address(this)) revert InvalidBand();
        if (
            maxDeviationBips != 0
                && (referenceSqrtPriceX96 <= TickMath.MIN_SQRT_PRICE
                    || referenceSqrtPriceX96 >= TickMath.MAX_SQRT_PRICE)
        ) revert InvalidBand();
        PoolId id = key.toId();
        bands[id] = Band(referenceSqrtPriceX96, maxDeviationBips);
        emit BandSet(id, referenceSqrtPriceX96, maxDeviationBips);
    }

    function withdrawFees(Currency currency, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        currency.transfer(to, amount);
        emit FeesWithdrawn(currency, to, amount);
    }

    function _beforeSwap(address, PoolKey calldata key, SwapParams calldata, bytes calldata)
        internal
        view
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        _checkBand(key.toId());
        return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }

    function _afterSwap(address, PoolKey calldata key, SwapParams calldata params, BalanceDelta delta, bytes calldata)
        internal
        override
        returns (bytes4, int128)
    {
        PoolId id = key.toId();
        _checkBand(id);

        bool specifiedIsToken0 = (params.amountSpecified < 0) == params.zeroForOne;
        (Currency currency, int128 amount) =
            specifiedIsToken0 ? (key.currency1, delta.amount1()) : (key.currency0, delta.amount0());
        uint256 fee = uint256(amount < 0 ? -int256(amount) : int256(amount)) * feeBips / BIPS;
        if (fee != 0) {
            poolManager.take(currency, address(this), fee);
            emit FeeCollected(id, currency, fee);
        }
        return (IHooks.afterSwap.selector, int128(uint128(fee)));
    }

    /// Reverts if the pool price differs from the reference by more than the band.
    /// Price is the square of the sqrt price, so the deviation is (s^2 - r^2) / r^2.
    function _checkBand(PoolId id) internal view {
        Band memory band = bands[id];
        if (band.maxDeviationBips == 0) return;
        (uint160 price,,,) = poolManager.getSlot0(id);
        uint256 anchor = band.referenceSqrtPriceX96;
        uint256 gap = price > anchor ? price - anchor : anchor - price;
        uint256 deviation = FullMath.mulDiv(FullMath.mulDiv(gap, uint256(price) + anchor, anchor), BIPS, anchor);
        if (deviation > band.maxDeviationBips) revert DeviationExceeded();
    }
}
