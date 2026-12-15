# USDC gas paymaster for ERC-4337 EntryPoint v0.8

A paymaster that pays a user operation's gas in ETH and collects the cost from the account in USDC, plus a protocol fee in basis points. It targets EntryPoint v0.8 and works with EIP-7702 accounts: a fresh EOA with no ETH can delegate to an account contract, approve the paymaster and start paying gas in USDC.

- Contract: [`src/UsdcGasPaymaster.sol`](src/UsdcGasPaymaster.sol)
- Tests: unit, fuzz, stateful invariant and a Base mainnet fork test, in [`test/`](test)
- Static analysis: [`audit/slither.txt`](audit/slither.txt)

## Why EntryPoint v0.8

v0.8 ([release notes](https://github.com/eth-infinitism/account-abstraction/releases/tag/v0.8.0)) matters for a token paymaster for three reasons:

1. **Correct gas figure in `postOp`.** In v0.7, the `actualGasCost` passed to `postOp` left out the 10% penalty on unused execution gas, so an ERC-20 paymaster charged users less than it actually paid. v0.8 includes it.
2. **Native EIP-7702.** An operation can carry the `0x7702` initCode marker. The UserOperation hash then commits to the account's delegate, and the bundler can include the EOA's authorization in the same transaction.
3. **EIP-712 UserOperation hashes,** so wallets and hardware signers can show what is being signed.

v0.8 is deployed at `0x4337084D9E255Ff0702461CF8895CE9E3b5Ff108` on Ethereum, Base and Arbitrum. v0.9 is ABI-compatible with it.

## How pricing works

ERC-7562 blocks the `TIMESTAMP` opcode (and other environment opcodes) during validation ([OP-011](https://eips.ethereum.org/EIPS/eip-7562#opcode-rules)). A Chainlink staleness check, or a Uniswap TWAP read (`observe()` uses `block.timestamp`), inside `validatePaymasterUserOp` would get the operation rejected by bundlers that follow the standard.

So the price is decided off-chain and signed:

1. The quote service reads Chainlink (and a TWAP, if used), rejects stale data and computes **USDC per ETH**.
2. It signs an EIP-712 `GasQuote` that binds that rate and a short validity window to every field of the operation (sender, nonce, call data, gas limits, gas fees), to this chain and to this paymaster.
3. Validation checks the signature and returns `validUntil`/`validAfter` to the EntryPoint, which enforces the window without the paymaster reading the clock.
4. In USDC mode, validation pre-charges the most the operation can cost. `postOp` works out the real cost at the signed rate, adds the fee and refunds the rest.

The paymaster must be staked: it reads its own storage and USDC balances during validation and returns a context.

### Modes

| Mode | Who pays | Typical use |
| --- | --- | --- |
| `Sponsored` | The paymaster, nothing charged | A new account's first operation, which approves the paymaster |
| `Usdc` | The account, in USDC at the signed rate plus `feeBps` | Every operation after that |

### `paymasterAndData` layout

| Bytes | Field |
| --- | --- |
| 0–19 | paymaster address |
| 20–35 | paymaster verification gas limit |
| 36–51 | postOp gas limit |
| 52 | mode (0 Sponsored, 1 Usdc) |
| 53–58 | validUntil (uint48) |
| 59–64 | validAfter (uint48) |
| 65–80 | usdcPerEth (uint128, USDC base units per 1 ETH) |
| 81–145 | quote signature (65 bytes) |

```
GasQuote(address sender,uint256 nonce,bytes32 initCodeHash,bytes32 callDataHash,bytes32 accountGasLimits,
         bytes32 paymasterGasLimits,uint256 preVerificationGas,bytes32 gasFees,uint8 mode,uint48 validUntil,
         uint48 validAfter,uint128 usdcPerEth)
domain: name "UsdcGasPaymaster", version "1", chainId, verifyingContract
```

### Gas after `postOp`

The EntryPoint measures `actualGasCost` before calling `postOp`, so the gas `postOp` and the EntryPoint spend afterwards would go unpaid. `postOpOverheadGas` covers it. With the optimized build it measures about 15,800 gas. The tests use 20,000 and check that the paymaster always recovers what it paid; the unit test also checks that the extra stays under 10,000 gas.

## Tests

```
forge test                                        # unit, fuzz and invariant tests
BASE_RPC_URL=https://base-rpc.publicnode.com forge test --match-path 'test/fork/*'
./scripts/coverage.sh --report summary            # coverage (raises the overhead, see the script)
```

| Suite | What it checks |
| --- | --- |
| `UsdcGasPaymaster.t.sol` | 7702 onboarding with zero ETH; the locally computed v0.8 UserOp hash matches the EntryPoint; USDC charge = gas at the signed rate plus fee, rest refunded; a reverted call still pays; expired and not-yet-valid quotes (AA32); unknown signer, edited rate and reused quote (AA34); missing allowance, bad length, unknown mode and zero rate (AA33); charge capped at the pre-charge; owner-only admin and limits |
| `testFuzz_chargeCoversPaymasterCost` | 1,000 runs over base fee, priority fee, fee headroom, ETH price and fee: the paymaster is always made whole and never charges above the pre-charge |
| `PaymasterInvariant.t.sol` | 64 runs × 50 calls of random USDC ops, sponsored ops, fee changes and withdrawals: never undercharges, never exceeds the pre-charge, USDC held equals USDC charged minus withdrawn, total USDC conserved |
| `BaseFork.t.sol` | Against Base mainnet: the deployed EntryPoint v0.8, native USDC and the Chainlink ETH/USD feed. A fresh EOA with no ETH delegates, approves, then sends USDC and pays its gas in USDC |

Results on the current commit: 22 tests pass (the fork test skips without `BASE_RPC_URL` and passes with it). Coverage of `UsdcGasPaymaster.sol`: 100% of lines, statements, branches and functions. Slither 0.11.6 reports one finding, `arbitrary-send-erc20` on the pre-charge. It is intended: only the EntryPoint can call validation, and the EntryPoint reverts the operation, transfer included, unless the account's own signature check passes.

## Not in this sample

A production deployment would add per-wallet and global limits in the quote service, a bound on how far a quoted rate may move from the last one, deployment scripts per chain, and monitoring of the paymaster's deposit and stake.

