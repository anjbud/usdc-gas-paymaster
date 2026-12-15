// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {EntryPoint} from "account-abstraction/core/EntryPoint.sol";
import {IEntryPoint} from "account-abstraction/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {UserOperationLib} from "account-abstraction/core/UserOperationLib.sol";
import {BaseAccount} from "account-abstraction/core/BaseAccount.sol";
import {Simple7702Account} from "account-abstraction/accounts/Simple7702Account.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {UsdcGasPaymaster} from "../../src/UsdcGasPaymaster.sol";

/// @dev Shared setup and UserOperation builders for unit and fork tests.
abstract contract PaymasterTestBase is Test {
    // Simple7702Account hardcodes the canonical EntryPoint v0.8 address.
    address internal constant ENTRY_POINT_V08 = 0x4337084D9E255Ff0702461CF8895CE9E3b5Ff108;

    uint256 internal constant VERIFICATION_GAS = 150_000;
    uint256 internal constant CALL_GAS = 100_000;
    uint256 internal constant PM_VERIFICATION_GAS = 150_000;
    uint256 internal constant POSTOP_GAS = 60_000;
    uint256 internal constant PRE_VERIFICATION_GAS = 50_000;

    IEntryPoint internal entryPoint;
    IERC20 internal usdc;
    UsdcGasPaymaster internal paymaster;
    address internal accountImpl;

    uint256 internal quoteSignerPk = 0xA11CE;
    address internal quoteSigner;
    uint256 internal userPk = 0xB0B;
    address internal user; // EOA that delegates to Simple7702Account
    address internal owner = makeAddr("owner");
    address payable internal bundler = payable(makeAddr("bundler"));
    address internal merchant = makeAddr("merchant");

    struct GasParams {
        uint256 maxPriorityFeePerGas;
        uint256 maxFeePerGas;
    }

    function _deployPaymaster(uint16 feeBps, uint256 overheadGas) internal {
        quoteSigner = vm.addr(quoteSignerPk);
        user = vm.addr(userPk);
        paymaster = new UsdcGasPaymaster(entryPoint, usdc, owner, quoteSigner, feeBps, overheadGas);
        vm.deal(owner, 10 ether);
        vm.startPrank(owner);
        paymaster.addStake{value: 1 ether}(1 days);
        paymaster.deposit{value: 5 ether}();
        vm.stopPrank();
    }

    // ------------------------------------------------------------------
    // UserOperation builders
    // ------------------------------------------------------------------

    function _baseOp(address sender, bytes memory callData, GasParams memory gas)
        internal
        view
        returns (PackedUserOperation memory op)
    {
        op.sender = sender;
        op.nonce = entryPoint.getNonce(sender, 0);
        op.callData = callData;
        op.accountGasLimits = bytes32((VERIFICATION_GAS << 128) | CALL_GAS);
        op.preVerificationGas = PRE_VERIFICATION_GAS;
        op.gasFees = bytes32((gas.maxPriorityFeePerGas << 128) | gas.maxFeePerGas);
    }

    function _paymasterAndData(
        UsdcGasPaymaster.Mode mode,
        uint48 validUntil,
        uint48 validAfter,
        uint128 usdcPerEth,
        bytes memory signature
    ) internal view returns (bytes memory) {
        return abi.encodePacked(
            address(paymaster),
            uint128(PM_VERIFICATION_GAS),
            uint128(POSTOP_GAS),
            uint8(mode),
            validUntil,
            validAfter,
            usdcPerEth,
            signature
        );
    }

    /// @dev Fills paymasterAndData with a quote signed by `signerPk`.
    function _attachQuote(
        PackedUserOperation memory op,
        UsdcGasPaymaster.Mode mode,
        uint48 validUntil,
        uint48 validAfter,
        uint128 usdcPerEth,
        uint256 signerPk
    ) internal view {
        op.paymasterAndData = _paymasterAndData(mode, validUntil, validAfter, usdcPerEth, new bytes(65));
        UsdcGasPaymaster.Quote memory quote = UsdcGasPaymaster.Quote(mode, validUntil, validAfter, usdcPerEth, "");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPk, paymaster.getQuoteDigest(op, quote));
        op.paymasterAndData = _paymasterAndData(mode, validUntil, validAfter, usdcPerEth, abi.encodePacked(r, s, v));
    }

    /// @dev EntryPoint v0.8 UserOperation hash, computed locally so an EIP-7702 operation can be
    ///      signed before its delegation exists on-chain (the authorization rides in the same transaction).
    function _userOpHash(PackedUserOperation memory op, address eip7702Delegate) internal view returns (bytes32) {
        bytes32 initCodeHash =
            eip7702Delegate != address(0) ? keccak256(abi.encodePacked(eip7702Delegate)) : keccak256(op.initCode);
        bytes32 structHash = keccak256(
            abi.encode(
                UserOperationLib.PACKED_USEROP_TYPEHASH,
                op.sender,
                op.nonce,
                initCodeHash,
                keccak256(op.callData),
                op.accountGasLimits,
                op.preVerificationGas,
                op.gasFees,
                keccak256(op.paymasterAndData)
            )
        );
        return
            MessageHashUtils.toTypedDataHash(
                EntryPoint(payable(address(entryPoint))).getDomainSeparatorV4(), structHash
            );
    }

    function _signOp(PackedUserOperation memory op, uint256 pk, address eip7702Delegate) internal view {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, _userOpHash(op, eip7702Delegate));
        op.signature = abi.encodePacked(r, s, v);
    }

    function _handle(PackedUserOperation memory op) internal {
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = op;
        vm.prank(bundler, bundler);
        entryPoint.handleOps(ops, bundler);
    }

    function _execute(address target, bytes memory data) internal pure returns (bytes memory) {
        return abi.encodeCall(BaseAccount.execute, (target, 0, data));
    }

    function _maxCostWei(PackedUserOperation memory op) internal pure returns (uint256) {
        uint256 maxFeePerGas = uint128(uint256(op.gasFees));
        return (VERIFICATION_GAS + CALL_GAS + PM_VERIFICATION_GAS + POSTOP_GAS + PRE_VERIFICATION_GAS) * maxFeePerGas;
    }

    /// @dev Returns the GasChargedInUsdc event fields from recorded logs.
    function _chargeFromLogs(Vm.Log[] memory logs)
        internal
        view
        returns (uint256 gasCostWei, uint256 usdcCharged, uint256 usdcFee)
    {
        bytes32 topic = UsdcGasPaymaster.GasChargedInUsdc.selector;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(paymaster) && logs[i].topics[0] == topic) {
                (gasCostWei,, usdcCharged, usdcFee) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint256));
                return (gasCostWei, usdcCharged, usdcFee);
            }
        }
        revert("GasChargedInUsdc not emitted");
    }

    /// @dev Delegates `user` to Simple7702Account through a sponsored first operation that also
    ///      approves the paymaster. The EOA holds no ETH at any point.
    function _onboardUser() internal {
        GasParams memory gas = GasParams(1 gwei, 2 gwei);
        PackedUserOperation memory op = _baseOp(
            user, _execute(address(usdc), abi.encodeCall(IERC20.approve, (address(paymaster), type(uint256).max))), gas
        );
        op.initCode = hex"7702";
        _attachQuote(op, UsdcGasPaymaster.Mode.Sponsored, uint48(block.timestamp + 120), 0, 0, quoteSignerPk);
        _signOp(op, userPk, accountImpl);

        vm.signAndAttachDelegation(accountImpl, userPk);
        _handle(op);
    }
}
