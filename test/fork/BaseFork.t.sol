// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Vm} from "forge-std/Test.sol";
import {IEntryPoint} from "account-abstraction/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {Simple7702Account} from "account-abstraction/accounts/Simple7702Account.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {UsdcGasPaymaster} from "../../src/UsdcGasPaymaster.sol";
import {PaymasterTestBase} from "../utils/PaymasterTestBase.sol";

interface IChainlinkFeed {
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
    function decimals() external view returns (uint8);
}

/// @dev Runs against Base mainnet state: the deployed EntryPoint v0.8, native USDC and the
///      Chainlink ETH/USD feed. Set BASE_RPC_URL to run; skipped otherwise.
contract BaseForkTest is PaymasterTestBase {
    address internal constant BASE_USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant BASE_ETH_USD_FEED = 0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70;
    uint256 internal constant MAX_FEED_AGE = 1 hours;

    bool internal forked;

    function setUp() public {
        string memory rpc = vm.envOr("BASE_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc);
        forked = true;

        entryPoint = IEntryPoint(ENTRY_POINT_V08);
        require(address(entryPoint).code.length > 0, "EntryPoint v0.8 not deployed");
        usdc = IERC20(BASE_USDC);
        accountImpl = address(new Simple7702Account());
        userPk = uint256(keccak256("usdc-gas-paymaster.fork.user"));
        _deployPaymaster(50, 20_000);
        deal(BASE_USDC, user, 100e6);
    }

    modifier onlyFork() {
        if (!forked) vm.skip(true);
        _;
    }

    /// What the quote service does off-chain: read Chainlink, reject stale data, convert to USDC per ETH.
    function _quoteUsdcPerEth() internal view returns (uint128) {
        IChainlinkFeed feed = IChainlinkFeed(BASE_ETH_USD_FEED);
        (, int256 answer,, uint256 updatedAt,) = feed.latestRoundData();
        require(answer > 0 && block.timestamp - updatedAt <= MAX_FEED_AGE, "stale feed");
        // answer has feed.decimals() decimals; USDC has 6.
        return uint128(Math.mulDiv(uint256(answer), 1e6, 10 ** feed.decimals()));
    }

    function test_fork_newEoaOnboardsAndPaysGasInUsdc() public onlyFork {
        assertEq(user.balance, 0);
        _onboardUser();
        assertEq(user.code, abi.encodePacked(hex"ef0100", accountImpl));
        assertEq(usdc.allowance(user, address(paymaster)), type(uint256).max);

        uint128 usdcPerEth = _quoteUsdcPerEth();
        uint256 priority = 0.001 gwei;
        PackedUserOperation memory op = _baseOp(
            user,
            _execute(BASE_USDC, abi.encodeCall(IERC20.transfer, (merchant, 5e6))),
            GasParams(priority, block.basefee * 2 + priority)
        );
        _attachQuote(op, UsdcGasPaymaster.Mode.Usdc, uint48(block.timestamp + 120), 0, usdcPerEth, quoteSignerPk);
        _signOp(op, userPk, address(0));

        uint256 depositBefore = paymaster.getDeposit();
        vm.recordLogs();
        _handle(op);
        (, uint256 charged,) = _chargeFromLogs(vm.getRecordedLogs());
        uint256 paidWei = depositBefore - paymaster.getDeposit();

        assertEq(usdc.balanceOf(merchant), 5e6);
        assertEq(usdc.balanceOf(user), 100e6 - 5e6 - charged);
        assertEq(usdc.balanceOf(address(paymaster)), charged);
        assertGe(charged, Math.mulDiv(paidWei, usdcPerEth, 1e18, Math.Rounding.Ceil));
        assertEq(user.balance, 0, "user never held ETH");
    }
}
