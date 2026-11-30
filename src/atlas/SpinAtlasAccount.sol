// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Withdrawable} from "../utils/Withdrawable.sol";

interface ISwapRouter02 {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}

interface IWETH9 {
    function withdraw(uint256 amount) external;
    function balanceOf(address) external view returns (uint256);
}

/// LayerZero's OFT interface, as USDT0 implements it.
interface IOFT {
    struct SendParam {
        uint32 dstEid;
        bytes32 to;
        uint256 amountLD;
        uint256 minAmountLD;
        bytes extraOptions;
        bytes composeMsg;
        bytes oftCmd;
    }

    struct MessagingFee {
        uint256 nativeFee;
        uint256 lzTokenFee;
    }

    struct MessagingReceipt {
        bytes32 guid;
        uint64 nonce;
        MessagingFee fee;
    }

    struct OFTReceipt {
        uint256 amountSentLD;
        uint256 amountReceivedLD;
    }

    function quoteSend(SendParam calldata sendParam, bool payInLzToken) external view returns (MessagingFee memory);

    function send(SendParam calldata sendParam, MessagingFee calldata fee, address refundAddress)
        external
        payable
        returns (MessagingReceipt memory, OFTReceipt memory);
}

interface IAtlasSpokePool {
    function depositV3(
        address depositor,
        address recipient,
        address inputToken,
        address outputToken,
        uint256 inputAmount,
        uint256 outputAmount,
        uint256 destinationChainId,
        address exclusiveRelayer,
        uint32 quoteTimestamp,
        uint32 fillDeadline,
        uint32 exclusivityParameter,
        bytes calldata message
    ) external payable;
}

interface IERC6551RegistryAtlas {
    function account(address implementation, bytes32 salt, uint256 chainId, address tokenContract, uint256 tokenId)
        external
        view
        returns (address);
}

interface ISpinAtlasFactory {
    function isOperator(address) external view returns (bool);
    function admin() external view returns (address);
    function treasury() external view returns (address payable);
    function lastPingAt() external view returns (uint64);
    function atlasAddressOf(uint256 tokenId) external view returns (address);
    function atlasEid() external view returns (uint32);
    function atlasComposer() external view returns (bytes32);
    function atlasChainId() external view returns (uint32);
    function atlasOptions() external view returns (bytes memory);
    function poolFee() external view returns (uint24);
    function homeFeeBps() external view returns (uint16);
    function relayFeeBps() external view returns (uint16);
    function relayFeeFlat() external view returns (uint64);
    function minTransfer() external view returns (uint64);
    function gasFee() external view returns (uint64);
}

/**
 * @title SpinAtlasAccount
 * @notice One Spinner's account on Arbitrum, between its token-bound account on its home chain and
 * its wallet on ATLAS. It holds ETH and USDT0 in transit, and sends them to two places only:
 *
 * - To ATLAS (`deposit`): ETH is swapped to USDT0 on Uniswap and sent with USDT0's own LayerZero
 *   transfer to ATLAS's deposit composer, whose message names the Spinner's ATLAS address (set
 *   once on the factory). The LayerZero fee is paid in ETH from this account.
 * - Home (`sendHome`): USDT0 is swapped to ETH, the factory's `homeFeeBps` of the ETH goes to the
 *   factory's treasury, and the rest goes through Across to the Spinner's token-bound account on
 *   its home chain, whose address follows from the ERC-6551 registry.
 *
 * Operators (set on the factory) call it, and each operator call pays the operator the factory's
 * `gasFee` in ETH. Once the factory has had no ping for `IDLE_PERIOD`, anyone can send the
 * account's USDT0 and ETH home (`sendHomeWhenIdle`).
 *
 * The factory's admin can withdraw tokens other than ETH, WETH and USDT0 sent to this contract,
 * to the factory's treasury only.
 */
contract SpinAtlasAccount is Withdrawable {
    using SafeERC20 for IERC20;

    /// With no ping of the factory for this long, anyone can call `sendHomeWhenIdle`.
    uint256 public constant IDLE_PERIOD = 7 days;
    /// How long Across has to fill a transfer sent with `sendHomeWhenIdle`.
    uint32 public constant IDLE_FILL_PERIOD = 2 hours;

    address public immutable weth;
    IERC20 public immutable usdt0;
    /// USDT0's OFT: the contract whose `send` moves USDT0 to ATLAS.
    IOFT public immutable oft;
    ISwapRouter02 public immutable router;
    IAtlasSpokePool public immutable spokePool;
    /// The Spinner's home chain, WETH there, and how its token-bound account's address is found.
    uint256 public immutable homeChainId;
    address public immutable homeWeth;
    IERC6551RegistryAtlas public immutable registry;
    address public immutable accountImplementation;
    address public immutable collection;

    /// The factory that created this account: it names the operators, the settings and the admin.
    ISpinAtlasFactory public factory;
    uint256 public tokenId;

    event Deposited(address indexed atlasAddress, uint256 ethIn, uint256 usdt0Sent, uint256 lzFee);
    event SentHome(uint256 usdt0In, uint256 homeFee, uint256 inputAmount, uint256 outputAmount);
    event GasFeePaid(address indexed operator, uint256 amount);

    error AlreadyInitialized();
    error NotOperator();
    error NotAdmin();
    error NoTreasury();
    error NoAtlasAddress();
    error LzFeeOverBalance();
    error RelayFeeTooHigh();
    error OutputOverInput();
    error UnderMinimum();
    error NotIdle();
    error Stays();
    error EthSendFailed();

    modifier onlyOperator() {
        if (!factory.isOperator(msg.sender)) revert NotOperator();
        _;
    }

    constructor(
        address weth_,
        IERC20 usdt0_,
        IOFT oft_,
        ISwapRouter02 router_,
        IAtlasSpokePool spokePool_,
        uint256 homeChainId_,
        address homeWeth_,
        IERC6551RegistryAtlas registry_,
        address accountImplementation_,
        address collection_
    ) {
        // This contract itself is no one's account: it cannot be initialized.
        factory = ISpinAtlasFactory(address(this));
        weth = weth_;
        usdt0 = usdt0_;
        oft = oft_;
        router = router_;
        spokePool = spokePool_;
        homeChainId = homeChainId_;
        homeWeth = homeWeth_;
        registry = registry_;
        accountImplementation = accountImplementation_;
        collection = collection_;
    }

    /// @notice Sets the Spinner this account belongs to, and the caller as its factory. Called once, by
    /// the factory, in the transaction that creates the account.
    function initialize(uint256 tokenId_) external {
        if (address(factory) != address(0)) revert AlreadyInitialized();
        factory = ISpinAtlasFactory(msg.sender);
        tokenId = tokenId_;
    }

    /// ETH from Across, and from WETH when this account unwraps it.
    receive() external payable {}

    /// @notice Whether the factory has had no ping for `IDLE_PERIOD`.
    function idle() public view returns (bool) {
        return block.timestamp >= uint256(factory.lastPingAt()) + IDLE_PERIOD;
    }

    /// @notice The Spinner's token-bound account on its home chain: where `sendHome` sends ETH.
    function homeAccount() public view returns (address) {
        return registry.account(accountImplementation, bytes32(0), homeChainId, collection, tokenId);
    }

    /// @notice USDT0's transfer of `amount` to the Spinner's ATLAS address, as `deposit` sends it.
    function atlasSendParam(uint256 amount) public view returns (IOFT.SendParam memory) {
        address atlas = factory.atlasAddressOf(tokenId);
        if (atlas == address(0)) revert NoAtlasAddress();
        return IOFT.SendParam({
            dstEid: factory.atlasEid(),
            to: factory.atlasComposer(),
            amountLD: amount,
            minAmountLD: amount,
            extraOptions: factory.atlasOptions(),
            composeMsg: abi.encode(factory.atlasChainId(), abi.encodePacked(atlas)),
            oftCmd: ""
        });
    }

    // ── Operator ────────────────────────────────────────────────────────

    /// @notice Swaps `ethIn` of this account's ETH to at least `minUsdt0` USDT0 and sends all of it to
    /// the Spinner's ATLAS address. The LayerZero fee comes from this account's other ETH.
    function deposit(uint256 ethIn, uint256 minUsdt0) external onlyOperator returns (uint256 sent, uint256 lzFee) {
        _payGasFee();
        sent = router.exactInputSingle{value: ethIn}(
            ISwapRouter02.ExactInputSingleParams({
                tokenIn: weth,
                tokenOut: address(usdt0),
                fee: factory.poolFee(),
                recipient: address(this),
                amountIn: ethIn,
                amountOutMinimum: minUsdt0,
                sqrtPriceLimitX96: 0
            })
        );
        IOFT.SendParam memory p = atlasSendParam(sent);
        IOFT.MessagingFee memory fee = oft.quoteSend(p, false);
        lzFee = fee.nativeFee;
        if (lzFee > address(this).balance) revert LzFeeOverBalance();
        usdt0.forceApprove(address(oft), sent);
        oft.send{value: lzFee}(p, fee, address(this));
        usdt0.forceApprove(address(oft), 0);
        emit Deposited(factory.atlasAddressOf(tokenId), ethIn, sent, lzFee);
    }

    /// @notice Swaps `usdt0In` of this account's USDT0 (none: no swap) to at least `minEth` ETH, then
    /// sends `inputAmount` of this account's ETH home: the factory's `homeFeeBps` of it to the treasury
    /// and the rest through Across to the Spinner's token-bound account. `outputAmount` is what
    /// arrives: at most what Across takes, and at least that less the largest relay fee (the
    /// factory's `relayFeeBps` of it, plus its `relayFeeFlat`). The other arguments are Across's
    /// (`depositV3`). An unfilled transfer is refunded to this account.
    function sendHome(
        uint256 usdt0In,
        uint256 minEth,
        uint256 inputAmount,
        uint256 outputAmount,
        address exclusiveRelayer,
        uint32 quoteTimestamp,
        uint32 fillDeadline,
        uint32 exclusivityParameter
    ) external onlyOperator {
        _payGasFee();
        _swapHome(usdt0In, minEth);
        _sendHome(
            usdt0In,
            inputAmount,
            outputAmount,
            exclusiveRelayer,
            quoteTimestamp,
            fillDeadline,
            exclusivityParameter,
            false
        );
    }

    // ── Anyone while the factory is idle ────────────────────────────────

    /// @notice While the factory is idle, anyone swaps this account's USDT0 to at least `minEth` ETH
    /// and sends all its ETH home, as `sendHome` does. The terms are fixed: the amount less the
    /// largest relay fee arrives, any relayer can fill it, within `IDLE_FILL_PERIOD`.
    function sendHomeWhenIdle(uint256 minEth) external {
        if (!idle()) revert NotIdle();
        uint256 usdt0In = usdt0.balanceOf(address(this));
        _swapHome(usdt0In, minEth);
        uint256 amount = address(this).balance;
        uint256 toAcross = amount - (amount * factory.homeFeeBps()) / 10_000;
        _sendHome(
            usdt0In,
            amount,
            toAcross - _maxRelayFee(toAcross),
            address(0),
            uint32(block.timestamp),
            uint32(block.timestamp) + IDLE_FILL_PERIOD,
            0,
            true
        );
    }

    // ── Internal ────────────────────────────────────────────────────────

    /// Unwraps any WETH this account holds (an unfilled Across transfer can be refunded as WETH), then
    /// swaps `usdt0In` of its USDT0 (none: no swap) to at least `minEth` ETH.
    function _swapHome(uint256 usdt0In, uint256 minEth) internal {
        uint256 wrapped = IWETH9(weth).balanceOf(address(this));
        if (wrapped > 0) IWETH9(weth).withdraw(wrapped);
        if (usdt0In == 0) return;
        usdt0.forceApprove(address(router), usdt0In);
        uint256 out = router.exactInputSingle(
            ISwapRouter02.ExactInputSingleParams({
                tokenIn: address(usdt0),
                tokenOut: weth,
                fee: factory.poolFee(),
                recipient: address(this),
                amountIn: usdt0In,
                amountOutMinimum: minEth,
                sqrtPriceLimitX96: 0
            })
        );
        usdt0.forceApprove(address(router), 0);
        IWETH9(weth).withdraw(out);
    }

    /// The largest relay fee of a transfer of `amount`; reverts for an amount under the minimum.
    function _maxRelayFee(uint256 amount) internal view returns (uint256 fee) {
        if (amount < factory.minTransfer()) revert UnderMinimum();
        fee = (amount * factory.relayFeeBps()) / 10_000 + factory.relayFeeFlat();
        if (fee > amount) revert RelayFeeTooHigh();
    }

    function _sendHome(
        uint256 usdt0In,
        uint256 inputAmount,
        uint256 outputAmount,
        address exclusiveRelayer,
        uint32 quoteTimestamp,
        uint32 fillDeadline,
        uint32 exclusivityParameter,
        bool checked
    ) internal {
        uint256 homeFee = (inputAmount * factory.homeFeeBps()) / 10_000;
        uint256 toAcross = inputAmount - homeFee;
        if (!checked) {
            if (outputAmount > toAcross) revert OutputOverInput();
            if (outputAmount < toAcross - _maxRelayFee(toAcross)) revert RelayFeeTooHigh();
        }
        if (homeFee > 0) {
            address payable treasury = factory.treasury();
            if (treasury == address(0)) revert NoTreasury();
            _sendEth(treasury, homeFee);
        }
        spokePool.depositV3{value: toAcross}(
            address(this),
            homeAccount(),
            weth,
            homeWeth,
            toAcross,
            outputAmount,
            homeChainId,
            exclusiveRelayer,
            quoteTimestamp,
            fillDeadline,
            exclusivityParameter,
            ""
        );
        emit SentHome(usdt0In, homeFee, toAcross, outputAmount);
    }

    function _payGasFee() internal {
        uint256 fee = factory.gasFee();
        if (fee == 0) return;
        _sendEth(payable(msg.sender), fee);
        emit GasFeePaid(msg.sender, fee);
    }

    function _sendEth(address payable to, uint256 amount) internal {
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert EthSendFailed();
    }

    function _authorizeWithdraw(address token) internal view override {
        if (msg.sender != factory.admin()) revert NotAdmin();
        if (token == address(0) || token == weth || token == address(usdt0)) revert Stays();
    }

    function _withdrawTo() internal view override returns (address payable to) {
        to = factory.treasury();
        if (to == address(0)) revert NoTreasury();
    }
}
