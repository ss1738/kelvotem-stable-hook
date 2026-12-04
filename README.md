# StableAccountingHook

A Uniswap v4 hook that takes a fixed fee on every swap and halts a pool whose
price leaves a band set by the owner.

## Behaviour

- **Fee.** In `afterSwap` the hook takes `feeBips` of the unspecified currency with
  `poolManager.take` and keeps it in the hook. For an exact-input swap that is a share
  of the output. For an exact-output swap it is added to the input. `feeBips` is set in
  the constructor and cannot exceed `MAX_FEE_BIPS` (100, so 1%).
- **Circuit breaker.** The owner calls `setBand(key, referenceSqrtPriceX96, maxDeviationBips)`
  for a pool. Both `beforeSwap` and `afterSwap` revert with `DeviationExceeded` when the pool
  price differs from the reference by more than `maxDeviationBips` of price. Zero disables it.
- **Halt.** Once the price is outside the band, every swap reverts, including a swap back
  toward the reference. The owner reopens the pool by widening the band or setting it to zero.
- **Fees out.** The owner withdraws collected fees with `withdrawFees`.
- **Events.** `FeeCollected`, `BandSet`, `FeesWithdrawn`.

## Tests

```sh
git submodule update --init lib/v4-core lib/v4-periphery lib/v4-hooks-public
git -C lib/v4-core submodule update --init lib/forge-std lib/solmate
forge build
forge test
```

Each swap on the hooked pool is mirrored on a pool with the same parameters and no hook.
The hookless output gives the expected fee. The solvency test checks that the hook holds
exactly the fees, that the swapper, hook and manager together hold the same tokens as
before, and that both pools end at the same price and liquidity.

## Limits

- ERC-20 pairs only. A pool with a native currency reverts on the fee transfer.
- The hook address must carry the `beforeSwap`, `afterSwap` and `afterSwapReturnDelta`
  flags. Mine a salt with `HookMiner` from `v4-hooks-public` before deploying.
- Ownership is solmate `Owned`: a single-step transfer, with no timelock and no pause other than the band.
- The breaker reads the pool price from the PoolManager at swap time. It is not an oracle and does not see other venues.
- Fees are not distributed to liquidity providers. They stay in the hook until the owner withdraws them.
- This code has not been audited.

## Licence

MIT. See `LICENSE`.
