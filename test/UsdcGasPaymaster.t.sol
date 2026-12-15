// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Vm} from "forge-std/Test.sol";
import {IEntryPoint} from "account-abstraction/interfaces/IEntryPoint.sol";
import {IPaymaster} from "account-abstraction/interfaces/IPaymaster.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {Simple7702Account} from "account-abstraction/accounts/Simple7702Account.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {UsdcGasPaymaster} from "../src/UsdcGasPaymaster.sol";
import {MockUSDC} from "./mocks/MockUSDC.sol";
import {PaymasterTestBase} from "./utils/PaymasterTestBase.sol";

contract UsdcGasPaymasterTest is PaymasterTestBase {
    uint128 internal constant USDC_PER_ETH = 3_000e6; // $3,000 per ETH, in USDC base units
    uint16 internal constant FEE_BPS = 50; // 0.5%
    // Measured gas spent after postOp is metered (postOp itself plus the EntryPoint's tail) is about 15,800
    // with the optimized build. `forge coverage` turns the optimizer off, so scripts/coverage.sh raises both values.
    uint256 internal POSTOP_OVERHEAD_GAS = vm.envOr("POSTOP_OVERHEAD_GAS", uint256(20_000));
    uint256 internal OVERHEAD_TOLERANCE_GAS = vm.envOr("OVERHEAD_TOLERANCE_GAS", uint256(10_000));

    MockUSDC internal mockUsdc;

    function setUp() public {
        deployCodeTo("EntryPoint.sol:EntryPoint", ENTRY_POINT_V08);
        entryPoint = IEntryPoint(ENTRY_POINT_V08);
        accountImpl = address(new Simple7702Account());
        mockUsdc = new MockUSDC();
        usdc = IERC20(address(mockUsdc));
        _deployPaymaster(FEE_BPS, POSTOP_OVERHEAD_GAS);

        mockUsdc.mint(user, 1_000e6);
        vm.fee(0.5 gwei);
        vm.warp(1_765_000_000);
    }

    // ------------------------------------------------------------------
    // EIP-7702 onboarding
    // ------------------------------------------------------------------

    function test_firstOp_delegatesEoaAndApprovesPaymaster_withNoEth() public {
        assertEq(user.balance, 0);
        assertEq(user.code.length, 0);
        uint256 depositBefore = paymaster.getDeposit();

        _onboardUser();

        // The delegation was set by the authorization attached to the bundle transaction.
        assertEq(user.code, abi.encodePacked(hex"ef0100", accountImpl));
        assertEq(usdc.allowance(user, address(paymaster)), type(uint256).max);
        assertEq(usdc.balanceOf(user), 1_000e6, "sponsored op charges no USDC");
        assertEq(user.balance, 0);
        assertLt(paymaster.getDeposit(), depositBefore, "paymaster paid the gas");
    }

    function test_localUserOpHash_matchesEntryPoint() public {
        _onboardUser();
        PackedUserOperation memory op = _transferOp(25e6, GasParams(1 gwei, 2 gwei));
        op.initCode = hex"7702";
        assertEq(_userOpHash(op, accountImpl), entryPoint.getUserOpHash(op));
        op.initCode = "";
        assertEq(_userOpHash(op, address(0)), entryPoint.getUserOpHash(op));
    }

    // ------------------------------------------------------------------
    // USDC mode
    // ------------------------------------------------------------------

    function test_usdcMode_chargesGasPlusFee_andRefundsTheRest() public {
        _onboardUser();
        PackedUserOperation memory op = _transferOp(25e6, GasParams(1 gwei, 2 gwei));
        _attachQuote(op, UsdcGasPaymaster.Mode.Usdc, uint48(block.timestamp + 120), 0, USDC_PER_ETH, quoteSignerPk);
        _signOp(op, userPk, address(0));

        uint256 maxCharge = paymaster.maxUsdcCharge(_maxCostWei(op), USDC_PER_ETH);
        uint256 userBefore = usdc.balanceOf(user);
        uint256 depositBefore = paymaster.getDeposit();

        vm.recordLogs();
        _handle(op);
        (uint256 gasCostWei, uint256 charged, uint256 fee) = _chargeFromLogs(vm.getRecordedLogs());

        uint256 paidWei = depositBefore - paymaster.getDeposit();
        assertEq(usdc.balanceOf(merchant), 25e6);
        assertEq(usdc.balanceOf(user), userBefore - 25e6 - charged, "user pays transfer plus charge");
        assertEq(usdc.balanceOf(address(paymaster)), charged, "paymaster keeps only the charge");
        assertLt(charged, maxCharge, "unused pre-charge refunded");

        uint256 gasUsdc = Math.mulDiv(gasCostWei, USDC_PER_ETH, 1e18, Math.Rounding.Ceil);
        assertEq(fee, Math.ceilDiv(gasUsdc * FEE_BPS, 10_000));
        assertEq(charged, gasUsdc + fee);
        // The overhead covers the gas spent after postOp is measured, so the paymaster is made whole.
        assertGe(gasCostWei, paidWei, "charge covers everything the paymaster paid");
        assertLe(gasCostWei - paidWei, OVERHEAD_TOLERANCE_GAS * 1.5 gwei, "overhead stays close to the real cost");
    }

    function test_usdcMode_revertedCallStillPaysForGas() public {
        _onboardUser();
        // Transfer more than the account holds after the pre-charge: the call reverts, the op is still included.
        PackedUserOperation memory op = _transferOp(1_000e6, GasParams(1 gwei, 2 gwei));
        _attachQuote(op, UsdcGasPaymaster.Mode.Usdc, uint48(block.timestamp + 120), 0, USDC_PER_ETH, quoteSignerPk);
        _signOp(op, userPk, address(0));

        vm.recordLogs();
        _handle(op);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (, uint256 charged,) = _chargeFromLogs(logs);

        assertGt(charged, 0);
        assertEq(usdc.balanceOf(merchant), 0);
        assertEq(usdc.balanceOf(user), 1_000e6 - charged);
        assertFalse(_opSucceeded(logs));
    }

    // ------------------------------------------------------------------
    // Rejections
    // ------------------------------------------------------------------

    function test_rejectsExpiredQuote() public {
        _onboardUser();
        PackedUserOperation memory op = _transferOp(25e6, GasParams(1 gwei, 2 gwei));
        _attachQuote(op, UsdcGasPaymaster.Mode.Usdc, uint48(block.timestamp + 60), 0, USDC_PER_ETH, quoteSignerPk);
        _signOp(op, userPk, address(0));
        vm.warp(block.timestamp + 61);
        _expectFailedOp("AA32 paymaster expired or not due");
        _handle(op);
    }

    function test_rejectsQuoteNotYetValid() public {
        _onboardUser();
        PackedUserOperation memory op = _transferOp(25e6, GasParams(1 gwei, 2 gwei));
        _attachQuote(
            op,
            UsdcGasPaymaster.Mode.Usdc,
            uint48(block.timestamp + 600),
            uint48(block.timestamp + 300),
            USDC_PER_ETH,
            quoteSignerPk
        );
        _signOp(op, userPk, address(0));
        _expectFailedOp("AA32 paymaster expired or not due");
        _handle(op);
    }

    function test_rejectsQuoteFromUnknownSigner() public {
        _onboardUser();
        PackedUserOperation memory op = _transferOp(25e6, GasParams(1 gwei, 2 gwei));
        _attachQuote(op, UsdcGasPaymaster.Mode.Usdc, uint48(block.timestamp + 120), 0, USDC_PER_ETH, 0xBAD);
        _signOp(op, userPk, address(0));
        _expectFailedOp("AA34 signature error");
        _handle(op);
    }

    function test_rejectsRateEditedAfterSigning() public {
        _onboardUser();
        PackedUserOperation memory op = _transferOp(25e6, GasParams(1 gwei, 2 gwei));
        _attachQuote(op, UsdcGasPaymaster.Mode.Usdc, uint48(block.timestamp + 120), 0, USDC_PER_ETH, quoteSignerPk);
        // Keep the signature, halve the rate.
        bytes memory signature = _slice(op.paymasterAndData, op.paymasterAndData.length - 65, 65);
        op.paymasterAndData = _paymasterAndData(
            UsdcGasPaymaster.Mode.Usdc, uint48(block.timestamp + 120), 0, USDC_PER_ETH / 2, signature
        );
        _signOp(op, userPk, address(0));
        _expectFailedOp("AA34 signature error");
        _handle(op);
    }

    function test_rejectsSponsoredQuoteReusedForAnotherOp() public {
        _onboardUser();
        PackedUserOperation memory first = _transferOp(1e6, GasParams(1 gwei, 2 gwei));
        _attachQuote(first, UsdcGasPaymaster.Mode.Sponsored, uint48(block.timestamp + 120), 0, 0, quoteSignerPk);
        _signOp(first, userPk, address(0));
        _handle(first);

        // Same sponsored quote on a new operation (next nonce, different call).
        PackedUserOperation memory second = _transferOp(500e6, GasParams(1 gwei, 2 gwei));
        second.paymasterAndData = first.paymasterAndData;
        _signOp(second, userPk, address(0));
        _expectFailedOp("AA34 signature error");
        _handle(second);
    }

    function test_rejectsUsdcModeWithoutAllowance() public {
        _onboardUser();
        vm.prank(user);
        usdc.approve(address(paymaster), 0);

        PackedUserOperation memory op = _transferOp(25e6, GasParams(1 gwei, 2 gwei));
        _attachQuote(op, UsdcGasPaymaster.Mode.Usdc, uint48(block.timestamp + 120), 0, USDC_PER_ETH, quoteSignerPk);
        _signOp(op, userPk, address(0));
        vm.expectPartialRevert(IEntryPoint.FailedOpWithRevert.selector);
        _handle(op);
    }

    function test_rejectsMalformedPaymasterData() public {
        _onboardUser();
        PackedUserOperation memory op = _transferOp(25e6, GasParams(1 gwei, 2 gwei));
        _attachQuote(op, UsdcGasPaymaster.Mode.Usdc, uint48(block.timestamp + 120), 0, USDC_PER_ETH, quoteSignerPk);
        op.paymasterAndData = _slice(op.paymasterAndData, 0, op.paymasterAndData.length - 1);
        _signOp(op, userPk, address(0));
        vm.expectRevert(
            abi.encodeWithSelector(
                IEntryPoint.FailedOpWithRevert.selector,
                0,
                "AA33 reverted",
                abi.encodeWithSelector(UsdcGasPaymaster.InvalidPaymasterDataLength.selector, 145)
            )
        );
        _handle(op);
    }

    function test_rejectsUnknownMode() public {
        _onboardUser();
        PackedUserOperation memory op = _transferOp(25e6, GasParams(1 gwei, 2 gwei));
        _attachQuote(op, UsdcGasPaymaster.Mode.Usdc, uint48(block.timestamp + 120), 0, USDC_PER_ETH, quoteSignerPk);
        op.paymasterAndData[52] = bytes1(uint8(2));
        _signOp(op, userPk, address(0));
        vm.expectRevert(
            abi.encodeWithSelector(
                IEntryPoint.FailedOpWithRevert.selector,
                0,
                "AA33 reverted",
                abi.encodeWithSelector(UsdcGasPaymaster.InvalidMode.selector, 2)
            )
        );
        _handle(op);
    }

    function test_rejectsZeroRateInUsdcMode() public {
        _onboardUser();
        PackedUserOperation memory op = _transferOp(25e6, GasParams(1 gwei, 2 gwei));
        _attachQuote(op, UsdcGasPaymaster.Mode.Usdc, uint48(block.timestamp + 120), 0, 0, quoteSignerPk);
        _signOp(op, userPk, address(0));
        vm.expectRevert(
            abi.encodeWithSelector(
                IEntryPoint.FailedOpWithRevert.selector,
                0,
                "AA33 reverted",
                abi.encodeWithSelector(UsdcGasPaymaster.ZeroRate.selector)
            )
        );
        _handle(op);
    }

    /// If the overhead would push the charge past the pre-charge, the user pays the pre-charge and nothing more.
    function test_postOp_capsChargeAtPreCharge() public {
        uint256 maxCharge = 1_000;
        bytes memory context = abi.encode(user, bytes32(uint256(1)), uint256(USDC_PER_ETH), uint256(FEE_BPS), maxCharge);
        vm.expectEmit(address(paymaster));
        emit UsdcGasPaymaster.GasChargedInUsdc(
            user, bytes32(uint256(1)), 0.01 ether + POSTOP_OVERHEAD_GAS * 1 gwei, USDC_PER_ETH, maxCharge, 0
        );
        vm.prank(address(entryPoint));
        paymaster.postOp(IPaymaster.PostOpMode.opSucceeded, context, 0.01 ether, 1 gwei);
        assertEq(usdc.balanceOf(user), 1_000e6, "nothing refunded, nothing extra taken");
    }

    function test_constructor_rejectsZeroAddresses() public {
        vm.expectRevert(UsdcGasPaymaster.ZeroAddress.selector);
        new UsdcGasPaymaster(entryPoint, IERC20(address(0)), owner, quoteSigner, FEE_BPS, POSTOP_OVERHEAD_GAS);
        vm.expectRevert(UsdcGasPaymaster.ZeroAddress.selector);
        new UsdcGasPaymaster(entryPoint, usdc, address(0), quoteSigner, FEE_BPS, POSTOP_OVERHEAD_GAS);
        vm.expectRevert(UsdcGasPaymaster.ZeroAddress.selector);
        new UsdcGasPaymaster(entryPoint, usdc, owner, address(0), FEE_BPS, POSTOP_OVERHEAD_GAS);
    }

    function test_constructor_deployerCanBeOwner() public {
        UsdcGasPaymaster pm =
            new UsdcGasPaymaster(entryPoint, usdc, address(this), quoteSigner, FEE_BPS, POSTOP_OVERHEAD_GAS);
        assertEq(pm.owner(), address(this));
        assertEq(paymaster.owner(), owner);
    }

    function test_onlyEntryPointCanCallPaymasterHooks() public {
        PackedUserOperation memory op;
        vm.expectRevert("Sender not EntryPoint");
        paymaster.validatePaymasterUserOp(op, bytes32(0), 0);
    }

    // ------------------------------------------------------------------
    // Admin
    // ------------------------------------------------------------------

    function test_admin_onlyOwner() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
        paymaster.setFeeBps(10);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
        paymaster.setQuoteSigner(address(1));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
        paymaster.withdrawUsdc(address(this), 1);
    }

    function test_admin_limits() public {
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(UsdcGasPaymaster.FeeTooHigh.selector, 1_001));
        paymaster.setFeeBps(1_001);
        vm.expectRevert(abi.encodeWithSelector(UsdcGasPaymaster.OverheadTooHigh.selector, 200_001));
        paymaster.setPostOpOverheadGas(200_001);
        vm.expectRevert(UsdcGasPaymaster.ZeroAddress.selector);
        paymaster.setQuoteSigner(address(0));
        paymaster.setFeeBps(1_000);
        assertEq(paymaster.feeBps(), 1_000);
        vm.stopPrank();
    }

    function test_admin_withdrawsCollectedUsdc() public {
        _onboardUser();
        PackedUserOperation memory op = _transferOp(25e6, GasParams(1 gwei, 2 gwei));
        _attachQuote(op, UsdcGasPaymaster.Mode.Usdc, uint48(block.timestamp + 120), 0, USDC_PER_ETH, quoteSignerPk);
        _signOp(op, userPk, address(0));
        _handle(op);

        uint256 collected = usdc.balanceOf(address(paymaster));
        address treasury = makeAddr("treasury");
        vm.startPrank(owner);
        vm.expectRevert(UsdcGasPaymaster.ZeroAddress.selector);
        paymaster.withdrawUsdc(address(0), collected);
        paymaster.withdrawUsdc(treasury, collected);
        vm.stopPrank();
        assertEq(usdc.balanceOf(treasury), collected);
    }

    // ------------------------------------------------------------------
    // Fuzz
    // ------------------------------------------------------------------

    /// Across gas prices, ETH prices and fee settings: the op goes through, the paymaster recovers
    /// at least what it paid (at the quoted rate), the user never pays more than the pre-charge,
    /// and the paymaster holds exactly what it charged.
    function testFuzz_chargeCoversPaymasterCost(
        uint256 baseFee,
        uint256 priorityFee,
        uint256 headroom,
        uint128 usdcPerEth,
        uint16 feeBps
    ) public {
        baseFee = bound(baseFee, 0.001 gwei, 300 gwei);
        priorityFee = bound(priorityFee, 0, 50 gwei);
        headroom = bound(headroom, 0, 300 gwei);
        usdcPerEth = uint128(bound(usdcPerEth, 100e6, 50_000e6));
        feeBps = uint16(bound(feeBps, 0, paymaster.MAX_FEE_BPS()));

        vm.prank(owner);
        paymaster.setFeeBps(feeBps);
        mockUsdc.mint(user, 1_000_000e6);
        _onboardUser();
        vm.fee(baseFee);

        PackedUserOperation memory op = _transferOp(25e6, GasParams(priorityFee, baseFee + priorityFee + headroom));
        _attachQuote(op, UsdcGasPaymaster.Mode.Usdc, uint48(block.timestamp + 120), 0, usdcPerEth, quoteSignerPk);
        _signOp(op, userPk, address(0));

        uint256 maxCharge = paymaster.maxUsdcCharge(_maxCostWei(op), usdcPerEth);
        uint256 userBefore = usdc.balanceOf(user);
        uint256 pmUsdcBefore = usdc.balanceOf(address(paymaster));
        uint256 depositBefore = paymaster.getDeposit();

        vm.recordLogs();
        _handle(op);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (uint256 gasCostWei, uint256 charged,) = _chargeFromLogs(logs);

        uint256 paidWei = depositBefore - paymaster.getDeposit();
        assertTrue(_opSucceeded(logs));
        assertGe(gasCostWei, paidWei, "paymaster made whole in wei");
        assertGe(charged, Math.mulDiv(paidWei, usdcPerEth, 1e18, Math.Rounding.Ceil), "paymaster made whole in USDC");
        assertLe(charged, maxCharge, "never above pre-charge");
        assertEq(userBefore - usdc.balanceOf(user), 25e6 + charged);
        assertEq(usdc.balanceOf(address(paymaster)) - pmUsdcBefore, charged);
    }

    // ------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------

    function _transferOp(uint256 amount, GasParams memory gas) internal view returns (PackedUserOperation memory) {
        return _baseOp(user, _execute(address(usdc), abi.encodeCall(IERC20.transfer, (merchant, amount))), gas);
    }

    function _expectFailedOp(string memory reason) internal {
        vm.expectRevert(abi.encodeWithSelector(IEntryPoint.FailedOp.selector, 0, reason));
    }

    function _opSucceeded(Vm.Log[] memory logs) internal view returns (bool) {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(entryPoint) && logs[i].topics[0] == IEntryPoint.UserOperationEvent.selector)
            {
                (, bool success,,) = abi.decode(logs[i].data, (uint256, bool, uint256, uint256));
                return success;
            }
        }
        revert("UserOperationEvent not emitted");
    }

    function _slice(bytes memory data, uint256 start, uint256 length) internal pure returns (bytes memory out) {
        out = new bytes(length);
        for (uint256 i; i < length; i++) {
            out[i] = data[start + i];
        }
    }
}
