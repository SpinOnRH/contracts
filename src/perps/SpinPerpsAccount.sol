// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Withdrawable} from "../utils/Withdrawable.sol";

interface ICoreWriter {
    function sendRawAction(bytes calldata data) external;
}

interface ICoreDepositWallet {
    function deposit(uint256 amount, uint32 destinationDex) external;
}

interface ISpokePool {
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

interface ISpinPerpsFactory {
    function isOperator(address) external view returns (bool);
    function builder() external view returns (address);
    function builderFeeRate() external view returns (uint64);
    function relayFeeBps() external view returns (uint16);
    function relayFeeFlat() external view returns (uint64);
    function minTransfer() external view returns (uint64);
    function gasFee() external view returns (uint64);
    function lastPingAt() external view returns (uint64);
    function admin() external view returns (address);
    function treasury() external view returns (address payable);
}

/**
 * @title SpinPerpsAccount
 * @notice One Spinner's perps account on HyperEVM. The contract's address is its HyperCore
 * account. It holds USDC, moves it between HyperEVM and HyperCore, and sends it to one place
 * only: the inbox on the Spinner's home chain, through Across, with the Spinner's token id.
 *
 * Operators (set on the factory) call it. An API wallet (`setUp`) places the account's orders
 * on HyperCore; an API wallet cannot withdraw funds or send them to another account. Once the
 * factory has had no ping for `IDLE_PERIOD`, anyone can call `fromCore` and `sendHomeWhenIdle`.
 *
 * The operator pays this chain's gas. Each `sendHome` pays the calling operator the factory's
 * `gasFee`, in USDC, for the gas of the account's calls.
 *
 * HyperCore applies an action after the transaction that sends it, or not at all (an account
 * that is not active, an amount above the balance): the events say what was sent.
 *
 * Every account of one factory belongs to one collection. USDC leaves only through Across.
 *
 * The factory's admin can withdraw ETH and tokens other than USDC sent to this contract, to the
 * factory's treasury only.
 */
contract SpinPerpsAccount is Withdrawable {
    using SafeERC20 for IERC20;

    ICoreWriter public constant CORE_WRITER = ICoreWriter(0x3333333333333333333333333333333333333333);
    /// The HyperCore address that moves USDC to this address on HyperEVM.
    address public constant USDC_SYSTEM = 0x2000000000000000000000000000000000000000;
    /// USDC's token index on HyperCore.
    uint64 public constant USDC_CORE_TOKEN = 0;
    /// HyperCore spot amounts of USDC have two decimals more than HyperEVM amounts.
    uint64 public constant CORE_WEI_PER_UNIT = 100;
    /// With no ping of the factory for this long, anyone can call `fromCore` and `sendHomeWhenIdle`.
    uint256 public constant IDLE_PERIOD = 7 days;
    /// How long Across has to fill a transfer sent with `sendHomeWhenIdle`.
    uint32 public constant IDLE_FILL_PERIOD = 2 hours;

    uint8 private constant ACTION_SPOT_SEND = 6;
    uint8 private constant ACTION_USD_CLASS_TRANSFER = 7;
    uint8 private constant ACTION_ADD_API_WALLET = 9;
    uint8 private constant ACTION_APPROVE_BUILDER_FEE = 12;
    uint8 private constant ACTION_SEND_ASSET = 13;
    uint8 private constant ACTION_SET_ABSTRACTION = 16;

    IERC20 public immutable usdc;
    ICoreDepositWallet public immutable coreDepositWallet;
    ISpokePool public immutable spokePool;
    /// The Spinner's home chain, the token USDC becomes there, and the inbox that receives it.
    uint256 public immutable homeChainId;
    address public immutable homeToken;
    address public immutable homeInbox;

    /// The factory that created this account: it names the operators, the builder and the admin.
    ISpinPerpsFactory public factory;
    uint256 public tokenId;

    event SetUp(address indexed agent, address indexed builder, uint64 builderFeeRate);
    event ToCore(uint256 amount, uint32 dex);
    event FromCore(uint64 perpAmount, uint64 spotAmount);
    event SentToSelf(uint32 sourceDex, uint32 destinationDex, uint64 amount);
    event AbstractionSet(uint8 mode);
    event SentHome(uint256 inputAmount, uint256 outputAmount);
    event GasFeePaid(address indexed operator, uint256 amount);

    error AlreadyInitialized();
    error NotOperator();
    error NotAdmin();
    error NoTreasury();
    error RelayFeeTooHigh();
    error OutputOverInput();
    error UnderMinimum();
    error NotIdle();
    error UsdcStays();

    modifier onlyOperator() {
        if (!factory.isOperator(msg.sender)) revert NotOperator();
        _;
    }

    /// Operators, and anyone while the factory is idle.
    modifier operatorOrIdle() {
        if (!factory.isOperator(msg.sender) && !idle()) revert NotOperator();
        _;
    }

    constructor(
        IERC20 usdc_,
        ICoreDepositWallet coreDepositWallet_,
        ISpokePool spokePool_,
        uint256 homeChainId_,
        address homeToken_,
        address homeInbox_
    ) {
        // This contract itself is no one's account: it cannot be initialized.
        factory = ISpinPerpsFactory(address(this));
        usdc = usdc_;
        coreDepositWallet = coreDepositWallet_;
        spokePool = spokePool_;
        homeChainId = homeChainId_;
        homeToken = homeToken_;
        homeInbox = homeInbox_;
    }

    /// @notice Sets the Spinner this account belongs to, and the caller as its factory. Called once, by
    /// the factory, in the transaction that creates the account.
    function initialize(uint256 tokenId_) external {
        if (address(factory) != address(0)) revert AlreadyInitialized();
        factory = ISpinPerpsFactory(msg.sender);
        tokenId = tokenId_;
    }

    /// @notice Whether the factory has had no ping for `IDLE_PERIOD`.
    function idle() public view returns (bool) {
        return block.timestamp >= uint256(factory.lastPingAt()) + IDLE_PERIOD;
    }

    // ── Operator ────────────────────────────────────────────────────────

    /// @notice Makes `agent` the account's API wallet on HyperCore, and approves the factory's builder
    /// fee if a builder is set. Calling it again replaces the API wallet.
    function setUp(address agent) external onlyOperator {
        _core(ACTION_ADD_API_WALLET, abi.encode(agent, ""));
        address builder = factory.builder();
        uint64 rate = factory.builderFeeRate();
        if (builder != address(0)) _core(ACTION_APPROVE_BUILDER_FEE, abi.encode(rate, builder));
        emit SetUp(agent, builder, rate);
    }

    /// @notice Moves `amount` of this contract's USDC into its HyperCore account, to the perps dex `dex`
    /// (0: the main one; the largest uint32: the spot balance).
    function toCore(uint256 amount, uint32 dex) external onlyOperator {
        usdc.forceApprove(address(coreDepositWallet), amount);
        coreDepositWallet.deposit(amount, dex);
        usdc.forceApprove(address(coreDepositWallet), 0);
        emit ToCore(amount, dex);
    }

    /// @notice Moves USDC on HyperCore between this account's own balances: from the dex `sourceDex`
    /// to the dex `destinationDex` (the largest uint32: the spot balance). `amount` is in HyperCore's
    /// units of the token (8 decimals for USDC), not HyperEVM's.
    function sendToSelf(uint32 sourceDex, uint32 destinationDex, uint64 amount) external onlyOperator {
        _core(
            ACTION_SEND_ASSET,
            abi.encode(address(this), address(0), sourceDex, destinationDex, USDC_CORE_TOKEN, amount)
        );
        emit SentToSelf(sourceDex, destinationDex, amount);
    }

    /// @notice Sets this account's abstraction mode on HyperCore (1: none, 2: unified account, 3: portfolio margin).
    function setAbstraction(uint8 mode) external onlyOperator {
        _core(ACTION_SET_ABSTRACTION, abi.encode(address(this), mode));
        emit AbstractionSet(mode);
    }

    /// @notice Sends `inputAmount` of this contract's USDC to the Spinner's home chain through Across.
    /// The recipient is the home inbox and the message is this account's token id; neither can be
    /// chosen. `inputAmount` is at least the factory's `minTransfer`. `outputAmount` is what arrives:
    /// at most `inputAmount`, and at least `inputAmount` less the largest relay fee (the factory's
    /// `relayFeeBps` of the amount, plus its `relayFeeFlat`). The other arguments are Across's
    /// (`depositV3`). An unfilled transfer is refunded to this contract. Besides `inputAmount`, the
    /// factory's `gasFee` of USDC goes to the calling operator.
    function sendHome(
        uint256 inputAmount,
        uint256 outputAmount,
        address exclusiveRelayer,
        uint32 quoteTimestamp,
        uint32 fillDeadline,
        uint32 exclusivityParameter
    ) external onlyOperator {
        if (outputAmount > inputAmount) revert OutputOverInput();
        if (outputAmount < inputAmount - _maxRelayFee(inputAmount)) revert RelayFeeTooHigh();
        _sendHome(inputAmount, outputAmount, exclusiveRelayer, quoteTimestamp, fillDeadline, exclusivityParameter);
        uint256 fee = factory.gasFee();
        if (fee > 0) {
            usdc.safeTransfer(msg.sender, fee);
            emit GasFeePaid(msg.sender, fee);
        }
    }

    // ── Operator, or anyone while the factory is idle ───────────────────

    /// @notice Moves USDC from this account on HyperCore to this contract on HyperEVM: first
    /// `perpAmount` from the main perps balance to the spot balance, then `spotAmount` from the spot
    /// balance to HyperEVM. Both in USDC's HyperEVM units (6 decimals); either may be zero. HyperCore
    /// applies each one after this transaction, if the balance covers it.
    function fromCore(uint64 perpAmount, uint64 spotAmount) external operatorOrIdle {
        if (perpAmount > 0) _core(ACTION_USD_CLASS_TRANSFER, abi.encode(perpAmount, false));
        if (spotAmount > 0) {
            _core(ACTION_SPOT_SEND, abi.encode(USDC_SYSTEM, USDC_CORE_TOKEN, spotAmount * CORE_WEI_PER_UNIT));
        }
        emit FromCore(perpAmount, spotAmount);
    }

    /// @notice While the factory is idle, anyone sends `inputAmount` of this contract's USDC home, as
    /// `sendHome` does. The terms are fixed: the amount less the largest relay fee arrives, any
    /// relayer can fill it, within `IDLE_FILL_PERIOD`.
    function sendHomeWhenIdle(uint256 inputAmount) external {
        if (!idle()) revert NotIdle();
        _sendHome(
            inputAmount,
            inputAmount - _maxRelayFee(inputAmount),
            address(0),
            uint32(block.timestamp),
            uint32(block.timestamp) + IDLE_FILL_PERIOD,
            0
        );
    }

    // ── Internal ────────────────────────────────────────────────────────

    /// The largest relay fee of a transfer of `amount`; reverts for an amount under the minimum.
    function _maxRelayFee(uint256 amount) internal view returns (uint256 fee) {
        if (amount < factory.minTransfer()) revert UnderMinimum();
        fee = (amount * factory.relayFeeBps()) / 10_000 + factory.relayFeeFlat();
        if (fee > amount) revert RelayFeeTooHigh();
    }

    function _sendHome(
        uint256 inputAmount,
        uint256 outputAmount,
        address exclusiveRelayer,
        uint32 quoteTimestamp,
        uint32 fillDeadline,
        uint32 exclusivityParameter
    ) internal {
        usdc.forceApprove(address(spokePool), inputAmount);
        spokePool.depositV3(
            address(this),
            homeInbox,
            address(usdc),
            homeToken,
            inputAmount,
            outputAmount,
            homeChainId,
            exclusiveRelayer,
            quoteTimestamp,
            fillDeadline,
            exclusivityParameter,
            abi.encode(tokenId)
        );
        usdc.forceApprove(address(spokePool), 0);
        emit SentHome(inputAmount, outputAmount);
    }

    /// One HyperCore action: the encoding version (1), the action's id in three bytes, then its fields.
    function _core(uint8 action, bytes memory fields) internal {
        CORE_WRITER.sendRawAction(abi.encodePacked(uint8(1), uint24(action), fields));
    }

    function _authorizeWithdraw(address token) internal view override {
        if (msg.sender != factory.admin()) revert NotAdmin();
        if (token == address(usdc)) revert UsdcStays();
    }

    function _withdrawTo() internal view override returns (address payable to) {
        to = factory.treasury();
        if (to == address(0)) revert NoTreasury();
    }
}
