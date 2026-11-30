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

/// A Chainlink price feed.
interface IPriceFeed {
    function decimals() external view returns (uint8);
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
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
    function maxSlippageBps() external view returns (uint16);
    function priceMaxAge() external view returns (uint32);
    function relayFeeBps() external view returns (uint16);
    function relayFeeFlat() external view returns (uint64);
    function minTransfer() external view returns (uint64);
}

/**
 * @title SpinAtlasAccount
 * @notice One Spinner's account on Arbitrum, between its token-bound account on its home chain and
 * its wallet on ATLAS. It holds ETH and USDT0 in transit, and sends them to two places only:
 *
 * - To ATLAS (`deposit`): ETH is swapped to USDT0 on Uniswap and sent with USDT0's own LayerZero
 *   transfer to ATLAS's deposit composer, whose message names the Spinner's ATLAS address (set
 *   once on the factory). The LayerZero fee is paid in ETH from this account.
 * - Home (`sendHome`): USDT0 is swapped to ETH, which goes through Across to the Spinner's
 *   token-bound account on its home chain, whose address follows from the ERC-6551 registry.
 *
 * Across pays a contract in WETH: WETH this account holds is unwrapped before each of these.
 *
 * Every swap gives at least the Chainlink ETH / USD price less the factory's `maxSlippageBps`,
 * with USDT0 counted as one dollar; the caller's own minimum applies besides. A price older than
 * the factory's `priceMaxAge` stops the swap.
 *
 * Operators call it through the factory, which measures the gas of each call: this account pays
 * it back to the operator (`payOperator`), within the factory's caps. Once the factory has had no
 * ping for `IDLE_PERIOD`, anyone can send the account's USDT0 and ETH home (`sendHomeWhenIdle`).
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
    /// The least time Across has to fill a transfer an operator sends.
    uint32 public constant MIN_FILL_PERIOD = 10 minutes;

    address public immutable weth;
    IERC20 public immutable usdt0;
    /// USDT0's OFT: the contract whose `send` moves USDT0 to ATLAS.
    IOFT public immutable oft;
    ISwapRouter02 public immutable router;
    IAtlasSpokePool public immutable spokePool;
    /// Chainlink's ETH / USD feed on this chain.
    IPriceFeed public immutable ethUsd;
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
    event SentHome(uint256 usdt0In, uint256 inputAmount, uint256 outputAmount);
    event GasRefunded(address indexed operator, uint256 amount);

    error AlreadyInitialized();
    error NotFactory();
    error NotAdmin();
    error NoTreasury();
    error NoAtlasAddress();
    error StalePrice();
    error LzFeeOverBalance();
    error LzFeeTooHigh();
    error FillTooSoon();
    error NotSelf();
    error RelayFeeTooHigh();
    error OutputOverInput();
    error UnderMinimum();
    error NotIdle();
    error Stays();
    error EthSendFailed();

    /// The factory, for an operator: it checks the operator, and measures the gas the account pays back.
    modifier onlyFactory() {
        if (msg.sender != address(factory)) revert NotFactory();
        _;
    }

    constructor(
        address weth_,
        IERC20 usdt0_,
        IOFT oft_,
        ISwapRouter02 router_,
        IAtlasSpokePool spokePool_,
        IPriceFeed ethUsd_,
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
        ethUsd = ethUsd_;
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

    /// @notice The least USDT0 a swap of `ethIn` ETH must give: Chainlink's price less `maxSlippageBps`.
    function minUsdt0For(uint256 ethIn) public view returns (uint256) {
        (uint256 price, uint256 unit) = _ethPrice();
        // ETH has 18 decimals and USDT0 has 6.
        return (ethIn * price * (10_000 - factory.maxSlippageBps())) / (unit * 1e12 * 10_000);
    }

    /// @notice The least ETH a swap of `usdt0In` USDT0 must give: Chainlink's price less `maxSlippageBps`.
    function minEthFor(uint256 usdt0In) public view returns (uint256) {
        (uint256 price, uint256 unit) = _ethPrice();
        return (usdt0In * unit * 1e12 * (10_000 - factory.maxSlippageBps())) / (price * 10_000);
    }

    // ── Operator ────────────────────────────────────────────────────────

    /// @notice Swaps `ethIn` of this account's ETH (at least the factory's `minTransfer`) to USDT0 and
    /// sends all of it to the Spinner's ATLAS address. The swap gives at least `minUsdt0`, and at least
    /// `minUsdt0For(ethIn)`. The LayerZero fee, at most `maxLzFee`, comes from this account's other
    /// ETH. Called by the factory (`SpinAtlasFactory.deposit`), for an operator.
    function deposit(uint256 ethIn, uint256 minUsdt0, uint256 maxLzFee)
        external
        onlyFactory
        returns (uint256 sent, uint256 lzFee)
    {
        if (ethIn < factory.minTransfer()) revert UnderMinimum();
        _unwrap();
        uint256 floor = minUsdt0For(ethIn);
        sent = router.exactInputSingle{value: ethIn}(
            ISwapRouter02.ExactInputSingleParams({
                tokenIn: weth,
                tokenOut: address(usdt0),
                fee: factory.poolFee(),
                recipient: address(this),
                amountIn: ethIn,
                amountOutMinimum: minUsdt0 > floor ? minUsdt0 : floor,
                sqrtPriceLimitX96: 0
            })
        );
        IOFT.SendParam memory p = atlasSendParam(sent);
        IOFT.MessagingFee memory fee = oft.quoteSend(p, false);
        lzFee = fee.nativeFee;
        if (lzFee > maxLzFee) revert LzFeeTooHigh();
        if (lzFee > address(this).balance) revert LzFeeOverBalance();
        usdt0.forceApprove(address(oft), sent);
        oft.send{value: lzFee}(p, fee, address(this));
        usdt0.forceApprove(address(oft), 0);
        emit Deposited(factory.atlasAddressOf(tokenId), ethIn, sent, lzFee);
    }

    /// @notice Swaps `usdt0In` of this account's USDT0 (none: no swap) to ETH, at least `minEth` and at
    /// least `minEthFor(usdt0In)`, then sends `inputAmount` of this account's ETH through Across to the
    /// Spinner's token-bound account on its home chain. `outputAmount` is what arrives: at most
    /// `inputAmount`, and at least `inputAmount` less the largest relay fee (the factory's
    /// `relayFeeBps` of it, plus its `relayFeeFlat`). `fillDeadline` is at least `MIN_FILL_PERIOD` from
    /// now. The other arguments are Across's (`depositV3`). An unfilled transfer is refunded to this
    /// account. Called by the factory (`SpinAtlasFactory.sendHome`), for an operator.
    function sendHome(
        uint256 usdt0In,
        uint256 minEth,
        uint256 inputAmount,
        uint256 outputAmount,
        address exclusiveRelayer,
        uint32 quoteTimestamp,
        uint32 fillDeadline,
        uint32 exclusivityParameter
    ) external onlyFactory {
        _unwrap();
        _swapHome(usdt0In, minEth);
        if (fillDeadline < block.timestamp + MIN_FILL_PERIOD) revert FillTooSoon();
        if (outputAmount > inputAmount) revert OutputOverInput();
        if (outputAmount < inputAmount - _maxRelayFee(inputAmount)) revert RelayFeeTooHigh();
        _sendHome(
            usdt0In, inputAmount, outputAmount, exclusiveRelayer, quoteTimestamp, fillDeadline, exclusivityParameter
        );
    }

    // ── Anyone while the factory is idle ────────────────────────────────

    /// @notice While the factory is idle, anyone swaps this account's USDT0 to ETH (at least
    /// `minEthFor` of it) and sends all its ETH home, as `sendHome` does. A swap that cannot be made
    /// (no price, a market under the price's floor, an amount too small to swap) leaves the USDT0 here
    /// for a later call, and the ETH still goes. The terms are fixed: the amount less the largest relay
    /// fee arrives, any relayer can fill it, within `IDLE_FILL_PERIOD`.
    function sendHomeWhenIdle() external {
        if (!idle()) revert NotIdle();
        _unwrap();
        uint256 usdt0In = usdt0.balanceOf(address(this));
        if (usdt0In > 0) {
            try this.swapHomeSelf(usdt0In) {}
            catch {
                usdt0In = 0;
            }
        }
        uint256 amount = address(this).balance;
        _sendHome(
            usdt0In,
            amount,
            amount - _maxRelayFee(amount),
            address(0),
            uint32(block.timestamp),
            uint32(block.timestamp) + IDLE_FILL_PERIOD,
            0
        );
    }

    /// @notice Pays `operator` back the gas of a call the factory measured: `amount`, or all this
    /// account's ETH when it holds less. Called by the factory only.
    function payOperator(address payable operator, uint256 amount) external onlyFactory returns (uint256 paid) {
        paid = amount < address(this).balance ? amount : address(this).balance;
        if (paid == 0) return 0;
        _sendEth(operator, paid);
        emit GasRefunded(operator, paid);
    }

    /// @notice The idle path's swap, as a call of this account to itself, so that a swap that fails
    /// does not stop the ETH from going home.
    function swapHomeSelf(uint256 usdt0In) external {
        if (msg.sender != address(this)) revert NotSelf();
        _swapHome(usdt0In, 0);
    }

    // ── Internal ────────────────────────────────────────────────────────

    /// Chainlink's ETH / USD price and the feed's unit (10 to its decimals); reverts for no price, or one
    /// older than the factory's `priceMaxAge`.
    function _ethPrice() internal view returns (uint256 price, uint256 unit) {
        (, int256 answer,, uint256 updatedAt,) = ethUsd.latestRoundData();
        if (answer <= 0 || block.timestamp > updatedAt + factory.priceMaxAge()) revert StalePrice();
        price = uint256(answer);
        unit = 10 ** ethUsd.decimals();
    }

    /// Unwraps the WETH this account holds: Across pays a contract in WETH, a transfer in and a refund.
    function _unwrap() internal {
        uint256 wrapped = IWETH9(weth).balanceOf(address(this));
        if (wrapped > 0) IWETH9(weth).withdraw(wrapped);
    }

    /// Swaps `usdt0In` of this account's USDT0 (none: no swap) to ETH: at least `minEth`, and at least
    /// the price's floor.
    function _swapHome(uint256 usdt0In, uint256 minEth) internal {
        if (usdt0In == 0) return;
        uint256 floor = minEthFor(usdt0In);
        usdt0.forceApprove(address(router), usdt0In);
        uint256 out = router.exactInputSingle(
            ISwapRouter02.ExactInputSingleParams({
                tokenIn: address(usdt0),
                tokenOut: weth,
                fee: factory.poolFee(),
                recipient: address(this),
                amountIn: usdt0In,
                amountOutMinimum: minEth > floor ? minEth : floor,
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
        uint32 exclusivityParameter
    ) internal {
        spokePool.depositV3{value: inputAmount}(
            address(this),
            homeAccount(),
            weth,
            homeWeth,
            inputAmount,
            outputAmount,
            homeChainId,
            exclusiveRelayer,
            quoteTimestamp,
            fillDeadline,
            exclusivityParameter,
            ""
        );
        emit SentHome(usdt0In, inputAmount, outputAmount);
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
