// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {ImmutableState} from "@uniswap/v4-periphery/src/base/ImmutableState.sol";
import {StableAccountingHook} from "../src/StableAccountingHook.sol";

/// Every swap on the hooked pool is mirrored on a pool with the same parameters and no hook.
/// The hookless output is the unspecified amount before the fee, so it gives the expected fee.
contract StableAccountingHookTest is Deployers {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint256 internal constant FEE_BIPS = 30;
    uint160 internal constant FLAGS =
        Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;

    address internal owner = makeAddr("owner");
    address internal treasury = makeAddr("treasury");
    StableAccountingHook internal hook;
    PoolKey internal hooked;
    PoolKey internal plain;
    MockERC20 internal token0;
    MockERC20 internal token1;

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();
        address addr = address(FLAGS | (uint160(0x4444) << 144));
        deployCodeTo("StableAccountingHook.sol:StableAccountingHook", abi.encode(manager, owner, FEE_BIPS), addr);
        hook = StableAccountingHook(addr);
        hooked = _pool(IHooks(addr));
        plain = _pool(IHooks(address(0)));
        token0 = MockERC20(Currency.unwrap(currency0));
        token1 = MockERC20(Currency.unwrap(currency1));
    }

    function test_constructor_enforcesFeeCap() public {
        address ok = address(FLAGS | (uint160(0x5555) << 144));
        deployCodeTo("StableAccountingHook.sol:StableAccountingHook", abi.encode(manager, owner, 100), ok);
        assertEq(StableAccountingHook(ok).feeBips(), 100);

        // deployCodeTo replaces the revert reason, so only the failure itself is checked.
        address bad = address(FLAGS | (uint160(0x6666) << 144));
        vm.expectRevert();
        deployCodeTo("StableAccountingHook.sol:StableAccountingHook", abi.encode(manager, owner, 101), bad);
    }

    function test_onlyPoolManager() public {
        vm.expectRevert(ImmutableState.NotPoolManager.selector);
        hook.afterSwap(address(this), hooked, SwapParams(true, -1, 0), BalanceDelta.wrap(0), "");
    }

    function test_exactInput_takesFeeFromOutput() public {
        BalanceDelta ref = _swap(plain, true, -1e15);
        uint256 rawOut = _abs(ref.amount1());
        uint256 fee = rawOut * FEE_BIPS / 10_000;

        vm.expectEmit(true, true, false, true, address(hook));
        emit StableAccountingHook.FeeCollected(hooked.toId(), currency1, fee);
        BalanceDelta d = _swap(hooked, true, -1e15);

        assertEq(d.amount0(), ref.amount0());
        assertEq(_abs(d.amount1()), rawOut - fee);
        assertEq(token1.balanceOf(address(hook)), fee);
        assertEq(token0.balanceOf(address(hook)), 0);
    }

    function test_exactOutput_takesFeeFromInput() public {
        BalanceDelta ref = _swap(plain, true, 1e15);
        uint256 rawIn = _abs(ref.amount0());
        uint256 fee = rawIn * FEE_BIPS / 10_000;

        vm.expectEmit(true, true, false, true, address(hook));
        emit StableAccountingHook.FeeCollected(hooked.toId(), currency0, fee);
        BalanceDelta d = _swap(hooked, true, 1e15);

        assertEq(d.amount1(), ref.amount1());
        assertEq(_abs(d.amount0()), rawIn + fee);
        assertEq(token0.balanceOf(address(hook)), fee);
    }

    function test_solvency_acrossMixedSwaps() public {
        uint256[3] memory before_ = _totals();
        uint256 fee0;
        uint256 fee1;
        int256[4] memory amounts = [int256(-1e15), 3e14, -5e14, 2e15];
        bool[4] memory directions = [true, false, false, true];
        for (uint256 i; i < amounts.length; ++i) {
            BalanceDelta ref = _swap(plain, directions[i], amounts[i]);
            _swap(hooked, directions[i], amounts[i]);
            bool specifiedIsToken0 = (amounts[i] < 0) == directions[i];
            if (specifiedIsToken0) fee1 += _abs(ref.amount1()) * FEE_BIPS / 10_000;
            else fee0 += _abs(ref.amount0()) * FEE_BIPS / 10_000;
        }

        // The hook holds exactly the fees, and no token left the swapper, hook and manager.
        assertEq(token0.balanceOf(address(hook)), fee0);
        assertEq(token1.balanceOf(address(hook)), fee1);
        uint256[3] memory after_ = _totals();
        assertEq(after_[0], before_[0]);
        assertEq(after_[1], before_[1]);
        assertEq(token0.balanceOf(address(swapRouter)) + token1.balanceOf(address(swapRouter)), 0);

        // The pool moved exactly as the hookless twin did, so the fee did not touch pool accounting.
        (uint160 hookedPrice,,,) = manager.getSlot0(hooked.toId());
        (uint160 plainPrice,,,) = manager.getSlot0(plain.toId());
        assertEq(hookedPrice, plainPrice);
        assertEq(manager.getLiquidity(hooked.toId()), manager.getLiquidity(plain.toId()));
    }

    function testFuzz_feeMatchesTwin(uint256 amount, bool zeroForOne) public {
        amount = bound(amount, 1e3, 1e16);
        BalanceDelta ref = _swap(plain, zeroForOne, -int256(amount));
        _swap(hooked, zeroForOne, -int256(amount));
        uint256 rawOut = _abs(zeroForOne ? ref.amount1() : ref.amount0());
        uint256 held = (zeroForOne ? token1 : token0).balanceOf(address(hook));
        assertEq(held, rawOut * FEE_BIPS / 10_000);
        assertLe(held * 10_000, rawOut * 100);
    }

    function test_breaker_blocksSwapThatLeavesBand() public {
        vm.prank(owner);
        hook.setBand(hooked, SQRT_PRICE_1_1, 10);
        _swap(hooked, true, -1e12);

        vm.expectRevert(_wrapped(IHooks.afterSwap.selector));
        _swap(hooked, true, -2e17);
    }

    function test_breaker_haltsAllSwapsOutsideBandUntilOwnerReopens() public {
        _swap(hooked, true, -2e17);
        vm.prank(owner);
        hook.setBand(hooked, SQRT_PRICE_1_1, 10);

        // Even a swap back toward the reference is blocked while the price is outside the band.
        vm.expectRevert(_wrapped(IHooks.beforeSwap.selector));
        _swap(hooked, false, -1e12);

        vm.prank(owner);
        hook.setBand(hooked, SQRT_PRICE_1_1, 0);
        _swap(hooked, false, -1e12);
    }

    function test_setBand_ownerOnlyAndValidated() public {
        vm.expectRevert("UNAUTHORIZED");
        hook.setBand(hooked, SQRT_PRICE_1_1, 10);

        vm.startPrank(owner);
        vm.expectRevert(StableAccountingHook.InvalidBand.selector);
        hook.setBand(plain, SQRT_PRICE_1_1, 10);
        vm.expectRevert(StableAccountingHook.InvalidBand.selector);
        hook.setBand(hooked, 0, 10);

        vm.expectEmit(true, false, false, true, address(hook));
        emit StableAccountingHook.BandSet(hooked.toId(), SQRT_PRICE_1_1, 10);
        hook.setBand(hooked, SQRT_PRICE_1_1, 10);
        vm.stopPrank();
    }

    function test_withdrawFees() public {
        _swap(hooked, true, -1e15);
        uint256 fee = token1.balanceOf(address(hook));
        assertGt(fee, 0);

        vm.expectRevert("UNAUTHORIZED");
        hook.withdrawFees(currency1, treasury, fee);

        vm.startPrank(owner);
        vm.expectRevert(StableAccountingHook.ZeroAddress.selector);
        hook.withdrawFees(currency1, address(0), fee);
        vm.expectEmit(true, true, false, true, address(hook));
        emit StableAccountingHook.FeesWithdrawn(currency1, treasury, fee);
        hook.withdrawFees(currency1, treasury, fee);
        vm.stopPrank();

        assertEq(token1.balanceOf(treasury), fee);
        assertEq(token1.balanceOf(address(hook)), 0);
    }

    function _pool(IHooks hooks) internal returns (PoolKey memory k) {
        (k,) = initPool(currency0, currency1, hooks, 3000, 60, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            k, ModifyLiquidityParams({tickLower: -887220, tickUpper: 887220, liquidityDelta: 1e18, salt: 0}), ZERO_BYTES
        );
    }

    function _swap(PoolKey memory k, bool zeroForOne, int256 amountSpecified) internal returns (BalanceDelta) {
        return swapRouter.swap(
            k,
            SwapParams(zeroForOne, amountSpecified, zeroForOne ? MIN_PRICE_LIMIT : MAX_PRICE_LIMIT),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
    }

    /// Total of each token held by the swapper, the hook and the manager.
    function _totals() internal view returns (uint256[3] memory t) {
        address[3] memory parties = [address(this), address(hook), address(manager)];
        for (uint256 i; i < 3; ++i) {
            t[0] += token0.balanceOf(parties[i]);
            t[1] += token1.balanceOf(parties[i]);
        }
    }

    /// The PoolManager wraps a reverting hook callback in WrappedError.
    function _wrapped(bytes4 callbackSelector) internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            address(hook),
            callbackSelector,
            abi.encodePacked(StableAccountingHook.DeviationExceeded.selector),
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }

    function _abs(int128 x) internal pure returns (uint256) {
        return uint256(x < 0 ? -int256(x) : int256(x));
    }
}
