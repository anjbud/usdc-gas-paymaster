// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Vm} from "forge-std/Test.sol";
import {IEntryPoint} from "account-abstraction/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {Simple7702Account} from "account-abstraction/accounts/Simple7702Account.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {UsdcGasPaymaster} from "../../src/UsdcGasPaymaster.sol";
import {MockUSDC} from "../mocks/MockUSDC.sol";
import {PaymasterTestBase} from "../utils/PaymasterTestBase.sol";

/// @dev Drives random sequences of USDC-paid ops, sponsored ops, fee changes and withdrawals.
contract PaymasterHandler is PaymasterTestBase {
    address internal treasury = makeAddr("treasury");

    uint256 public ghostCharged;
    uint256 public ghostWithdrawn;
    uint256 public ghostUndercharged;
    uint256 public ghostOverMaxCharge;
    uint256 public usdcOps;
    uint256 public sponsoredOps;

    constructor(
        IEntryPoint entryPoint_,
        IERC20 usdc_,
        UsdcGasPaymaster paymaster_,
        address accountImpl_,
        uint256 quoteSignerPk_,
        uint256 userPk_,
        address owner_
    ) {
        entryPoint = entryPoint_;
        usdc = usdc_;
        paymaster = paymaster_;
        accountImpl = accountImpl_;
        quoteSignerPk = quoteSignerPk_;
        userPk = userPk_;
        user = vm.addr(userPk_);
        owner = owner_;
    }

    function payGasInUsdc(uint256 amount, uint256 baseFee, uint256 priorityFee, uint128 usdcPerEth) external {
        baseFee = bound(baseFee, 0.001 gwei, 200 gwei);
        priorityFee = bound(priorityFee, 0, 20 gwei);
        usdcPerEth = uint128(bound(usdcPerEth, 100e6, 50_000e6));
        // Mostly small transfers; one in ten asks for more than the balance, so the call reverts
        // and the op still pays for its gas.
        uint256 balance = usdc.balanceOf(user);
        amount = amount % 10 == 0 ? balance * 2 : bound(amount, 0, balance / 100);
        vm.fee(baseFee);

        PackedUserOperation memory op = _baseOp(
            user,
            _execute(address(usdc), abi.encodeCall(IERC20.transfer, (merchant, amount))),
            GasParams(priorityFee, baseFee + priorityFee)
        );
        _attachQuote(op, UsdcGasPaymaster.Mode.Usdc, uint48(block.timestamp + 120), 0, usdcPerEth, quoteSignerPk);
        _signOp(op, userPk, address(0));

        uint256 maxCharge = paymaster.maxUsdcCharge(_maxCostWei(op), usdcPerEth);
        if (usdc.balanceOf(user) < maxCharge) return; // a quote service would not quote this

        uint256 depositBefore = paymaster.getDeposit();
        vm.recordLogs();
        _handle(op);
        (, uint256 charged,) = _chargeFromLogs(vm.getRecordedLogs());
        uint256 paidWei = depositBefore - paymaster.getDeposit();

        ghostCharged += charged;
        usdcOps++;
        if (charged < Math.mulDiv(paidWei, usdcPerEth, 1e18, Math.Rounding.Ceil)) ghostUndercharged++;
        if (charged > maxCharge) ghostOverMaxCharge++;
    }

    function sponsoredTransfer(uint256 amount) external {
        amount = bound(amount, 0, usdc.balanceOf(user) / 100);
        vm.fee(1 gwei);
        PackedUserOperation memory op = _baseOp(
            user,
            _execute(address(usdc), abi.encodeCall(IERC20.transfer, (merchant, amount))),
            GasParams(1 gwei, 2 gwei)
        );
        _attachQuote(op, UsdcGasPaymaster.Mode.Sponsored, uint48(block.timestamp + 120), 0, 0, quoteSignerPk);
        _signOp(op, userPk, address(0));
        _handle(op);
        sponsoredOps++;
    }

    function setFee(uint16 feeBps) external {
        feeBps = uint16(bound(feeBps, 0, paymaster.MAX_FEE_BPS()));
        vm.prank(owner);
        paymaster.setFeeBps(feeBps);
    }

    function withdraw(uint256 amount) external {
        amount = bound(amount, 0, usdc.balanceOf(address(paymaster)));
        vm.prank(owner);
        paymaster.withdrawUsdc(treasury, amount);
        ghostWithdrawn += amount;
    }

    function treasuryAddress() external view returns (address) {
        return treasury;
    }

    function onboard() external {
        _onboardUser();
    }
}

contract PaymasterInvariantTest is PaymasterTestBase {
    uint256 internal constant MINTED = 10_000_000e6;

    PaymasterHandler internal handler;
    MockUSDC internal mockUsdc;

    function setUp() public {
        deployCodeTo("EntryPoint.sol:EntryPoint", ENTRY_POINT_V08);
        entryPoint = IEntryPoint(ENTRY_POINT_V08);
        accountImpl = address(new Simple7702Account());
        mockUsdc = new MockUSDC();
        usdc = IERC20(address(mockUsdc));
        _deployPaymaster(50, vm.envOr("POSTOP_OVERHEAD_GAS", uint256(20_000)));
        vm.deal(owner, 1_000 ether);
        vm.prank(owner);
        paymaster.deposit{value: 900 ether}();
        vm.warp(1_765_000_000);

        handler = new PaymasterHandler(entryPoint, usdc, paymaster, accountImpl, quoteSignerPk, userPk, owner);
        mockUsdc.mint(user, MINTED);
        vm.fee(1 gwei);
        handler.onboard();

        bytes4[] memory selectors = new bytes4[](4);
        selectors[0] = PaymasterHandler.payGasInUsdc.selector;
        selectors[1] = PaymasterHandler.sponsoredTransfer.selector;
        selectors[2] = PaymasterHandler.setFee.selector;
        selectors[3] = PaymasterHandler.withdraw.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    /// The paymaster recovers, at the quoted rate, at least the ETH it paid for every USDC op.
    function invariant_neverUndercharges() public view {
        assertEq(handler.ghostUndercharged(), 0);
    }

    function invariant_neverChargesAbovePreCharge() public view {
        assertEq(handler.ghostOverMaxCharge(), 0);
    }

    /// The paymaster holds exactly what it charged minus what the owner withdrew: no stuck pre-charges.
    function invariant_usdcLedgerMatches() public view {
        assertEq(usdc.balanceOf(address(paymaster)), handler.ghostCharged() - handler.ghostWithdrawn());
    }

    /// USDC only moves between the user, the merchant, the paymaster and the treasury.
    function invariant_usdcConserved() public view {
        assertEq(
            usdc.balanceOf(user) + usdc.balanceOf(merchant) + usdc.balanceOf(address(paymaster))
                + usdc.balanceOf(handler.treasuryAddress()),
            MINTED
        );
    }

    function afterInvariant() public view {
        // Make sure the campaign actually exercised USDC-paid operations.
        assertGt(handler.usdcOps(), 0);
    }
}
