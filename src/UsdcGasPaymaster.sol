// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {BasePaymaster} from "account-abstraction/core/BasePaymaster.sol";
import {IEntryPoint} from "account-abstraction/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {_packValidationData} from "account-abstraction/core/Helpers.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title UsdcGasPaymaster
/// @notice ERC-4337 paymaster for EntryPoint v0.8 that pays a user operation's gas in ETH
///         and collects the cost from the account in USDC, plus a protocol fee in basis points.
///
/// Pricing never reads an oracle during validation. ERC-7562 blocks the TIMESTAMP opcode
/// in the validation phase, so a Chainlink staleness check or a Uniswap TWAP read there
/// would get the operation rejected by bundlers that follow the standard. Instead, the quote
/// service reads the feeds off-chain and signs an EIP-712 quote (USDC per ETH, validity window)
/// bound to the exact operation. Validation checks that signature and returns the window to
/// the EntryPoint, which enforces it.
///
/// Two modes, both requiring a signed quote:
///  - Sponsored: the paymaster pays and charges nothing. Used, for example, for a new account's
///    first operation, which approves this paymaster to spend USDC.
///  - Usdc: validation pre-charges the maximum possible cost in USDC; postOp refunds whatever
///    the operation did not use, after adding the gas that is spent after postOp is measured.
///
/// The paymaster must be staked: it reads its own storage and returns a context during validation.
contract UsdcGasPaymaster is BasePaymaster, EIP712 {
    using SafeERC20 for IERC20;

    enum Mode {
        Sponsored,
        Usdc
    }

    /// @dev paymasterData layout, after the 52 static bytes of paymasterAndData:
    ///      [0]      mode        uint8
    ///      [1:7]    validUntil  uint48
    ///      [7:13]   validAfter  uint48
    ///      [13:29]  usdcPerEth  uint128, USDC base units per 1 ETH (0 in Sponsored mode)
    ///      [29:94]  signature   65 bytes, EIP-712 signature by quoteSigner
    uint256 private constant MODE_OFFSET = PAYMASTER_DATA_OFFSET;
    uint256 private constant VALID_UNTIL_OFFSET = MODE_OFFSET + 1;
    uint256 private constant VALID_AFTER_OFFSET = VALID_UNTIL_OFFSET + 6;
    uint256 private constant RATE_OFFSET = VALID_AFTER_OFFSET + 6;
    uint256 private constant SIGNATURE_OFFSET = RATE_OFFSET + 16;
    uint256 private constant PAYMASTER_AND_DATA_LENGTH = SIGNATURE_OFFSET + 65;

    uint256 public constant MAX_FEE_BPS = 1_000; // 10%
    uint256 public constant MAX_POSTOP_OVERHEAD_GAS = 200_000;
    uint256 private constant BPS = 10_000;
    uint256 private constant WEI_PER_ETH = 1e18;

    bytes32 public constant GAS_QUOTE_TYPEHASH = keccak256(
        "GasQuote(address sender,uint256 nonce,bytes32 initCodeHash,bytes32 callDataHash,bytes32 accountGasLimits,"
        "bytes32 paymasterGasLimits,uint256 preVerificationGas,bytes32 gasFees,uint8 mode,uint48 validUntil,"
        "uint48 validAfter,uint128 usdcPerEth)"
    );

    IERC20 public immutable usdc;

    /// @notice Key of the off-chain quote service.
    address public quoteSigner;
    /// @notice Protocol fee charged on top of gas, in basis points.
    uint16 public feeBps;
    /// @notice Gas spent after postOp is measured (postOp itself and the EntryPoint's tail), charged at the op's gas price.
    uint256 public postOpOverheadGas;

    event QuoteSignerSet(address indexed signer);
    event FeeBpsSet(uint16 feeBps);
    event PostOpOverheadGasSet(uint256 gas);
    event UsdcWithdrawn(address indexed to, uint256 amount);
    event GasChargedInUsdc(
        address indexed account,
        bytes32 indexed userOpHash,
        uint256 gasCostWei,
        uint256 usdcPerEth,
        uint256 usdcCharged,
        uint256 usdcFee
    );

    error InvalidPaymasterDataLength(uint256 length);
    error InvalidMode(uint8 mode);
    error ZeroRate();
    error ZeroAddress();
    error FeeTooHigh(uint256 feeBps);
    error OverheadTooHigh(uint256 gas);

    struct Quote {
        Mode mode;
        uint48 validUntil;
        uint48 validAfter;
        uint128 usdcPerEth;
        bytes signature;
    }

    constructor(
        IEntryPoint entryPoint_,
        IERC20 usdc_,
        address owner_,
        address quoteSigner_,
        uint16 feeBps_,
        uint256 postOpOverheadGas_
    ) BasePaymaster(entryPoint_) EIP712("UsdcGasPaymaster", "1") {
        if (address(usdc_) == address(0) || owner_ == address(0)) revert ZeroAddress();
        usdc = usdc_;
        _setQuoteSigner(quoteSigner_);
        _setFeeBps(feeBps_);
        _setPostOpOverheadGas(postOpOverheadGas_);
        if (owner_ != msg.sender) _transferOwnership(owner_);
    }

    // ---------------------------------------------------------------------
    // Validation and postOp
    // ---------------------------------------------------------------------

    function _validatePaymasterUserOp(PackedUserOperation calldata userOp, bytes32 userOpHash, uint256 maxCost)
        internal
        override
        returns (bytes memory context, uint256 validationData)
    {
        Quote memory quote = parsePaymasterAndData(userOp.paymasterAndData);

        // slither-disable-next-line unused-return
        (address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecover(getQuoteDigest(userOp, quote), quote.signature);
        if (err != ECDSA.RecoverError.NoError || recovered != quoteSigner) {
            // Report the failure to the EntryPoint (AA34) instead of reverting, as ERC-4337 expects.
            return ("", _packValidationData(true, quote.validUntil, quote.validAfter));
        }

        validationData = _packValidationData(false, quote.validUntil, quote.validAfter);
        if (quote.mode == Mode.Sponsored) {
            return ("", validationData);
        }

        if (quote.usdcPerEth == 0) revert ZeroRate();
        uint256 fee = feeBps;
        uint256 maxCharge = _usdcForGas(maxCost, quote.usdcPerEth, fee);

        // Pre-charge before execution, so the operation cannot move the funds or revoke the allowance first.
        // Pulling from `sender` is safe: unless the account's own signature check passes, the EntryPoint
        // rejects the operation and this transfer is reverted with it.
        // forge-lint: disable-next-line(arbitrary-send-erc20)
        usdc.safeTransferFrom(userOp.sender, address(this), maxCharge);

        context = abi.encode(userOp.sender, userOpHash, uint256(quote.usdcPerEth), fee, maxCharge);
    }

    function _postOp(PostOpMode, bytes calldata context, uint256 actualGasCost, uint256 actualUserOpFeePerGas)
        internal
        override
    {
        (address account, bytes32 userOpHash, uint256 usdcPerEth, uint256 fee, uint256 maxCharge) =
            abi.decode(context, (address, bytes32, uint256, uint256, uint256));

        // actualGasCost already includes the EntryPoint's penalty on unused execution gas (fixed in v0.8),
        // but not the gas used from here on.
        uint256 gasCostWei = actualGasCost + postOpOverheadGas * actualUserOpFeePerGas;
        uint256 gasUsdc = Math.mulDiv(gasCostWei, usdcPerEth, WEI_PER_ETH, Math.Rounding.Ceil);
        uint256 charge = gasUsdc + Math.ceilDiv(gasUsdc * fee, BPS);
        if (charge > maxCharge) charge = maxCharge;

        uint256 refund = maxCharge - charge;
        if (refund != 0) usdc.safeTransfer(account, refund);

        emit GasChargedInUsdc(
            account, userOpHash, gasCostWei, usdcPerEth, charge, charge > gasUsdc ? charge - gasUsdc : 0
        );
    }

    // ---------------------------------------------------------------------
    // Quote encoding (shared with the off-chain signer and the SDK)
    // ---------------------------------------------------------------------

    function parsePaymasterAndData(bytes calldata paymasterAndData) public pure returns (Quote memory quote) {
        if (paymasterAndData.length != PAYMASTER_AND_DATA_LENGTH) {
            revert InvalidPaymasterDataLength(paymasterAndData.length);
        }
        uint8 mode = uint8(paymasterAndData[MODE_OFFSET]);
        if (mode > uint8(Mode.Usdc)) revert InvalidMode(mode);
        quote.mode = Mode(mode);
        quote.validUntil = uint48(bytes6(paymasterAndData[VALID_UNTIL_OFFSET:VALID_AFTER_OFFSET]));
        quote.validAfter = uint48(bytes6(paymasterAndData[VALID_AFTER_OFFSET:RATE_OFFSET]));
        quote.usdcPerEth = uint128(bytes16(paymasterAndData[RATE_OFFSET:SIGNATURE_OFFSET]));
        quote.signature = paymasterAndData[SIGNATURE_OFFSET:];
    }

    /// @notice EIP-712 digest the quote service signs. Binds the quote to every field of the
    ///         operation except the paymaster signature itself, and to this chain and contract.
    function getQuoteDigest(PackedUserOperation calldata userOp, Quote memory quote) public view returns (bytes32) {
        bytes32 structHash = keccak256(
            abi.encode(
                GAS_QUOTE_TYPEHASH,
                userOp.sender,
                userOp.nonce,
                keccak256(userOp.initCode),
                keccak256(userOp.callData),
                userOp.accountGasLimits,
                bytes32(userOp.paymasterAndData[PAYMASTER_VALIDATION_GAS_OFFSET:PAYMASTER_DATA_OFFSET]),
                userOp.preVerificationGas,
                userOp.gasFees,
                uint8(quote.mode),
                quote.validUntil,
                quote.validAfter,
                quote.usdcPerEth
            )
        );
        return _hashTypedDataV4(structHash);
    }

    /// @notice Most USDC an operation with this maximum ETH cost can be charged at a given rate.
    function maxUsdcCharge(uint256 maxCostWei, uint128 usdcPerEth) external view returns (uint256) {
        return _usdcForGas(maxCostWei, usdcPerEth, feeBps);
    }

    // ---------------------------------------------------------------------
    // Admin
    // ---------------------------------------------------------------------

    function setQuoteSigner(address signer) external onlyOwner {
        _setQuoteSigner(signer);
    }

    function setFeeBps(uint16 newFeeBps) external onlyOwner {
        _setFeeBps(newFeeBps);
    }

    function setPostOpOverheadGas(uint256 gas) external onlyOwner {
        _setPostOpOverheadGas(gas);
    }

    /// @notice Withdraw collected USDC (gas reimbursements and fees).
    function withdrawUsdc(address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        usdc.safeTransfer(to, amount);
        emit UsdcWithdrawn(to, amount);
    }

    // ---------------------------------------------------------------------
    // Internal
    // ---------------------------------------------------------------------

    function _usdcForGas(uint256 costWei, uint256 usdcPerEth, uint256 fee) internal pure returns (uint256) {
        uint256 gasUsdc = Math.mulDiv(costWei, usdcPerEth, WEI_PER_ETH, Math.Rounding.Ceil);
        return gasUsdc + Math.ceilDiv(gasUsdc * fee, BPS);
    }

    function _setQuoteSigner(address signer) internal {
        if (signer == address(0)) revert ZeroAddress();
        quoteSigner = signer;
        emit QuoteSignerSet(signer);
    }

    function _setFeeBps(uint16 newFeeBps) internal {
        if (newFeeBps > MAX_FEE_BPS) revert FeeTooHigh(newFeeBps);
        feeBps = newFeeBps;
        emit FeeBpsSet(newFeeBps);
    }

    function _setPostOpOverheadGas(uint256 gas) internal {
        if (gas > MAX_POSTOP_OVERHEAD_GAS) revert OverheadTooHigh(gas);
        postOpOverheadGas = gas;
        emit PostOpOverheadGasSet(gas);
    }
}
