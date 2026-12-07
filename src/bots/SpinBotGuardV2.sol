// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";

import {IVenueAdapter} from "./IVenueAdapter.sol";
import {IVenueExit} from "./IVenueExit.sol";
import {IERC6551Account, IERC6551Executable, IERC6551Registry, ISpinners} from "./SpinBotGuard.sol";
import {Withdrawable} from "../utils/Withdrawable.sol";
import {RootHolder, IRootHolderRegistry} from "../utils/RootHolder.sol";

/// What a guard keeps for each account, as a later guard reads it (`SpinBotGuardV2.predecessor`).
interface IGuardState {
    function limits(address account, address holder)
        external
        view
        returns (uint128 maxTradeWei, uint128 maxDailyWei, uint64 expiresAt);
    function credit(address account, address token, bytes32 route) external view returns (uint256);
    function spend(address account) external view returns (uint64, uint192);
}

interface IAccountPermissions {
    function permissions(address holder, address caller) external view returns (bool);
}

/**
 * @title SpinBotGuardV2
 * @notice Executes trades for a Spinners token-bound account (ERC-6551) through
 * approved venue adapters.
 *
 * The Spinner's holder enables it per account: `setPermissions([guard], [true])` on the
 * account, and `configure` with an ETH limit per trade, an ETH limit per day
 * and an expiry. Both are keyed by the holder at the top of the Spinner's ownership
 * (`RootHolder`). Revoking either disables it. The Spinner must also be active
 * (`Spinners.isActive`); a transfer deactivates it.
 *
 * A guard can name an earlier guard (`predecessor`). An account moves from it once that guard has
 * no permission on the account: on the account's first use here, its limits, the day's count and,
 * route by route, its credits are read from the earlier guard and kept here. A holder who has
 * configured here keeps those limits.
 *
 * For each trade the guard runs the adapter's calls from the account, counts the ETH the calls
 * send from the account against the holder's limits (fee and gas refund included), whatever comes
 * back in during the trade, rejects calls to the account or to the guard, sends the fee (at most
 * 100% of the trade's ETH) to the treasury, and refunds the calling operator's gas from the
 * account. Limits and fees are measured in ETH. Zero limits stop every trade that sends ETH or
 * brings none in: sells still run, and so does a close whose only ETH is the venue's own charge
 * (`IVenueExit`). No limit stops a sell or such a close.
 *
 * The limit per day is a level: each count raises it and it falls back at the limit per day,
 * evenly over time. A trade that would raise it above the limit is refused.
 *
 * With a co-signer set, a trade also needs the co-signer's signature over the account, the
 * venue, the trade's `params`, a number used once and a deadline (EIP-712).
 *
 * The guard also measures the trade's token (`IVenueAdapter.Route`). Tokens a
 * trade brings in are credited to the account for that route; tokens can leave
 * through a route only as far as its credit goes, unless the route is open (a
 * launchpad's own curve or pool). So a sell goes through the pools its tokens
 * were bought in. If such a pool can no longer take a sale, the holder can
 * move the credit to another route (`moveCredit`), or allow every route
 * (`setAnyRoute`): then tokens leave through any route, as far as the account's
 * credit for the token over all routes goes.
 * The admin can withdraw any ETH or ERC-20 tokens sent to the guard itself, to the treasury only.
 *
 * The gas refund is the gas the trade used, plus `gasOverhead` for the parts
 * a contract cannot measure, at the transaction's gas price capped at
 * `maxGasPrice`, plus any parent-chain data fee, and never more than
 * `maxGasRefund`. It counts in the day's level. A trade whose
 * account cannot pay its fee and refund reverts. In a `tradeMany`, a trade
 * that reverts still pays its own gas when it can (`FailedTradeCharged`).
 */
contract SpinBotGuardV2 is Withdrawable, EIP712 {
    struct Limits {
        uint128 maxTradeWei;
        uint128 maxDailyWei;
        uint64 expiresAt;
    }

    /// One holder's settings for one account.
    struct Settings {
        uint128 maxTradeWei;
        uint128 maxDailyWei;
        uint64 expiresAt;
        /// The limits were set here (by `configure`, or read from the predecessor).
        bool configured;
        /// The account has moved from the predecessor for this holder.
        bool moved;
        /// The holder allows tokens to leave through every route.
        bool anyRoute;
    }

    /// The day's level and when it was last counted.
    struct Spend {
        uint64 at;
        uint192 level;
    }

    struct Credit {
        uint248 amount;
        /// The predecessor's credit for this route has been read.
        bool imported;
    }

    struct Trade {
        address account;
        IVenueAdapter venue;
        bytes params;
        /// Used once, over all accounts. Unused without a co-signer.
        uint256 nonce;
        /// The last second the co-signer's signature holds. Unused without a co-signer.
        uint256 deadline;
        bytes signature;
    }

    uint256 public constant VERSION = 2;
    /// The fee is a share of the trade's ETH: at most all of it, so that a sale can always pay it.
    uint16 public constant MAX_FEE_BPS = 10_000;
    /// Gas a failed trade's charge adds in a `tradeMany`: its TradeFailed event, the charge call and its event.
    uint256 public constant FAILED_TRADE_GAS = 15_000;
    /// The most of a failed trade's revert data that `TradeFailed` carries.
    uint256 public constant MAX_REASON_BYTES = 256;
    bytes32 public constant TRADE_TYPEHASH =
        keccak256("Trade(address account,address venue,bytes32 params,uint256 nonce,uint256 deadline)");
    /// ArbGasInfo: the current transaction's parent-chain data fee, on Arbitrum chains.
    address internal constant ARB_GAS_INFO = 0x000000000000000000000000000000000000006C;

    IERC6551Registry public immutable registry;
    /// The ERC-6551 implementation spinner accounts are created with (salt 0).
    address public immutable accountImplementation;
    /// The guard accounts move from; zero for none.
    IGuardState public immutable predecessor;
    /// The spinner NFT collection (the admin can change it: `setCollection`).
    address public collection;

    address public admin;
    /// Can pause, and remove a venue or an operator; cannot undo any of it.
    address public guardian;
    /// Signs each trade with the operator; zero for no second signature.
    address public cosigner;
    address public treasury;
    uint16 public feeBps;
    /// Gas per trade outside the measured part: the transaction's base cost and calldata, the limit update and the refund transfer.
    uint32 public gasOverhead;
    /// The same for each trade of a `tradeMany`: its share of the transaction's base cost, its own calldata and call, the limit update and its refund.
    uint32 public batchGasOverhead;
    /// The highest gas price a refund pays.
    uint256 public maxGasPrice;
    /// The most one trade refunds, in wei.
    uint256 public maxGasRefund;
    /// The most gas one trade of a `tradeMany` may use, so that one bad trade cannot use up the batch's gas.
    uint256 public tradeGasLimit = 10_000_000;
    bool public paused;
    mapping(address => bool) public isOperator;
    mapping(address => bool) public isVenue;

    /// account => holder => settings.
    mapping(address => mapping(address => Settings)) internal _settings;
    mapping(address => Spend) internal _spend;
    /// account => token => route id => tokens the account may still sell through that route.
    mapping(address => mapping(address => mapping(bytes32 => Credit))) internal _credit;
    /// account => token => the credits here of every route together.
    mapping(address => mapping(address => uint256)) public tokenCredit;
    /// The co-signed trades' numbers that are used, 256 a word.
    mapping(uint256 => uint256) internal _usedNonces;

    uint256 private _locked = 1;

    event Configured(address indexed account, address indexed owner, Limits limits);
    event AnyRouteSet(address indexed account, address indexed owner, bool anyRoute);
    event Moved(address indexed account, address indexed owner);
    event CreditImported(address indexed account, address indexed token, bytes32 route, uint256 amount);
    event Traded(address indexed account, address indexed venue, int256 ethDelta, uint256 fee, uint256 gasRefund);
    event VenueAdded(address indexed venue);
    event VenueRemoved(address indexed venue);
    event OperatorSet(address indexed operator, bool enabled);
    event AdminSet(address admin);
    event GuardianSet(address guardian);
    event CosignerSet(address cosigner);
    event TreasurySet(address treasury);
    event CollectionSet(address collection);
    event FeeSet(uint16 feeBps);
    event PausedSet(bool paused);
    event GasOverheadSet(uint32 gasOverhead, uint32 batchGasOverhead);
    event TradeFailed(address indexed account, uint256 index, bytes reason);
    event FailedTradeCharged(address indexed account, uint256 gasRefund);
    event GasCapsSet(uint256 maxGasPrice, uint256 maxGasRefund);
    event TradeGasLimitSet(uint256 tradeGasLimit);
    event CreditMoved(address indexed account, address indexed token, bytes32 from, bytes32 to, uint256 amount);

    error NotAdmin();
    error ZeroCollection();
    error NotOperator();
    error NotOwner();
    error NotSpinBot();
    error NotEnabled();
    error NotActive();
    error NotVenue();
    error ForbiddenTarget();
    error Paused();
    error OverTradeLimit();
    error OverDailyLimit();
    error FeeTooHigh();
    error NotSelf();
    error CannotPayGas();
    error Reentrant();
    error NoCredit();
    error NotCosigned();
    error PredecessorPermitted();
    error ReceiveOverride();
    error AmountTooLarge();

    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAdmin();
        _;
    }

    modifier adminOrGuardian() {
        if (msg.sender != admin && msg.sender != guardian) revert NotAdmin();
        _;
    }

    /// Operator calls: not paused, one at a time.
    modifier operatorCall() {
        if (!isOperator[msg.sender]) revert NotOperator();
        if (paused) revert Paused();
        if (_locked != 1) revert Reentrant();
        _locked = 2;
        _;
        _locked = 1;
    }

    constructor(
        IERC6551Registry registry_,
        address accountImplementation_,
        address collection_,
        address admin_,
        address treasury_,
        uint16 feeBps_,
        uint256 maxGasPrice_,
        uint256 maxGasRefund_,
        uint32 gasOverhead_,
        uint32 batchGasOverhead_,
        IGuardState predecessor_
    ) EIP712("SpinBotGuard", "2") {
        if (feeBps_ > MAX_FEE_BPS) revert FeeTooHigh();
        registry = registry_;
        accountImplementation = accountImplementation_;
        collection = collection_;
        admin = admin_;
        treasury = treasury_;
        feeBps = feeBps_;
        maxGasPrice = maxGasPrice_;
        maxGasRefund = maxGasRefund_;
        gasOverhead = gasOverhead_;
        batchGasOverhead = batchGasOverhead_;
        predecessor = predecessor_;
    }

    // ── Holder ──────────────────────────────────────────────────────────

    /// @notice Sets the bot's caps. Called by the Spinner's holder. A past expiry switches it off; zero caps
    /// stop buys and launches, and sells still run.
    function configure(address account, Limits calldata l) external {
        Settings storage s = _settings[account][_holderCalling(account)];
        s.maxTradeWei = l.maxTradeWei;
        s.maxDailyWei = l.maxDailyWei;
        s.expiresAt = l.expiresAt;
        s.configured = true;
        emit Configured(account, msg.sender, l);
    }

    /// @notice Allows the account's tokens to leave through every route (`true`), as far as its credit for
    /// the token over all routes goes, or only through the route that holds the credit (`false`, as at first).
    /// Called by the Spinner's holder.
    function setAnyRoute(address account, bool anyRoute_) external {
        _settings[account][_holderCalling(account)].anyRoute = anyRoute_;
        emit AnyRouteSet(account, msg.sender, anyRoute_);
    }

    /// @notice Moves `amount` of the account's credit for `token` from route `from` to route `to`, so the bot
    /// can sell those tokens through `to`. Called by the Spinner's holder.
    function moveCredit(address account, address token, bytes32 from, bytes32 to, uint256 amount) external {
        _move(account, _holderCalling(account));
        Credit storage a = _creditOf(account, token, from);
        if (amount > a.amount) revert NoCredit();
        a.amount -= uint248(amount);
        Credit storage b = _creditOf(account, token, to);
        b.amount = _uint248(uint256(b.amount) + amount);
        emit CreditMoved(account, token, from, to, amount);
    }

    /// @notice Reads the account's credits for `token` on `routes` from the predecessor, once each, for an
    /// account that has moved from it. Anyone may call it; a trade or `moveCredit` does the same for its own route.
    function importCredit(address account, address token, bytes32[] calldata routes) external {
        (address holder,) = _spinner(account);
        _move(account, holder);
        for (uint256 i = 0; i < routes.length; i++) {
            _creditOf(account, token, routes[i]);
        }
    }

    // ── Views ───────────────────────────────────────────────────────────

    /// @notice The limits `holder` has for `account`: those set here, else the predecessor's.
    function limits(address account, address holder)
        external
        view
        returns (uint128 maxTradeWei, uint128 maxDailyWei, uint64 expiresAt)
    {
        Settings storage s = _settings[account][holder];
        if (s.configured || address(predecessor) == address(0)) return (s.maxTradeWei, s.maxDailyWei, s.expiresAt);
        return predecessor.limits(account, holder);
    }

    /// @notice Whether `holder` allows `account`'s tokens to leave through every route.
    function anyRoute(address account, address holder) external view returns (bool) {
        return _settings[account][holder].anyRoute;
    }

    /// @notice Whether `account` has moved from the predecessor for `holder`.
    function moved(address account, address holder) external view returns (bool) {
        return _settings[account][holder].moved;
    }

    /// @notice The tokens `account` may still sell through `route`: its credit here, and the predecessor's until it is read.
    function credit(address account, address token, bytes32 route) external view returns (uint256) {
        Credit storage c = _credit[account][token][route];
        if (c.imported || address(predecessor) == address(0)) return c.amount;
        return uint256(c.amount) + predecessor.credit(account, token, route);
    }

    /// @notice The day's level as last counted, and when.
    function spend(address account) external view returns (uint64 at, uint192 level) {
        Spend storage s = _spend[account];
        return (s.at, s.level);
    }

    /// @notice The day's level now, falling at `maxDailyWei` a day.
    function levelNow(address account, uint256 maxDailyWei) public view returns (uint256) {
        Spend memory s = _spend[account];
        uint256 elapsed = block.timestamp - s.at;
        if (elapsed >= 1 days) return 0;
        uint256 fallen = (maxDailyWei * elapsed) / 1 days;
        return s.level > fallen ? s.level - fallen : 0;
    }

    /// @notice Whether a co-signed trade's number is used.
    function nonceUsed(uint256 nonce) external view returns (bool) {
        return _usedNonces[nonce >> 8] & (1 << (nonce & 0xff)) != 0;
    }

    /// @notice What the co-signer signs for a trade (EIP-712).
    function tradeDigest(address account, IVenueAdapter venue, bytes calldata params, uint256 nonce, uint256 deadline)
        public
        view
        returns (bytes32)
    {
        return _hashTypedDataV4(keccak256(abi.encode(TRADE_TYPEHASH, account, venue, keccak256(params), nonce, deadline)));
    }

    // ── Operator ────────────────────────────────────────────────────────

    /// @notice One trade on `t.venue`, for `t.account`. `t.params` is the venue's own encoding.
    /// @return ethDelta The change in the account's ETH before the fee and gas refund (negative = spent).
    function trade(Trade calldata t) external operatorCall returns (int256 ethDelta) {
        uint256 gasAtStart = gasleft();
        if (!_cosigned(t)) revert NotCosigned();
        return _trade(t.account, t.venue, t.params, msg.sender, gasAtStart, gasOverhead, _parentChainFee());
    }

    /// @notice Several trades in one transaction, for different accounts. Each runs on its own: one that
    /// reverts is skipped (`TradeFailed`, with its reason) and the others go through. Each account refunds
    /// its own trade's gas, plus `batchGasOverhead` and its share of the parent-chain fee. A trade that
    /// reverts still pays its own gas, as a failed transaction would (`FailedTradeCharged`), within the
    /// holder's limits and if the account can pay; otherwise that charge is skipped. A trade without the
    /// co-signer's signature is skipped and pays nothing.
    /// @return ok Which trades went through.
    function tradeMany(Trade[] calldata trades) external operatorCall returns (bool[] memory ok) {
        ok = new bool[](trades.length);
        uint256 feeShare = trades.length == 0 ? 0 : _parentChainFee() / trades.length;
        // A batch of one bears the whole transaction's fixed cost alone, as a single trade does.
        uint256 overhead = trades.length == 1 ? gasOverhead : batchGasOverhead;
        for (uint256 i = 0; i < trades.length; i++) {
            Trade calldata t = trades[i];
            uint256 gasBefore = gasleft();
            // The number is used here, outside the trade's own call: a trade that reverts cannot be sent again.
            if (!_cosigned(t)) {
                emit TradeFailed(t.account, i, abi.encodeWithSelector(NotCosigned.selector));
                continue;
            }
            bytes memory reason;
            (ok[i], reason) = _callSelf(
                abi.encodeCall(this.tradeFor, (t.account, t.venue, t.params, msg.sender, feeShare, overhead)), tradeGasLimit
            );
            if (!ok[i]) {
                emit TradeFailed(t.account, i, reason);
                // Measured in this frame: an inner call sees less gas left (63/64), so it cannot measure the failed call itself.
                try this.chargeFor(t.account, gasBefore - gasleft(), msg.sender, feeShare, overhead + FAILED_TRADE_GAS) {} catch {}
            }
        }
    }

    /// @notice A failed trade's gas, charged to its account (`tradeMany`). Only the guard itself calls it.
    function chargeFor(address account, uint256 gasUsed, address operator, uint256 parentFeeShare, uint256 overhead) external {
        uint256 gasAtStart = gasleft() + gasUsed;
        if (msg.sender != address(this)) revert NotSelf();
        (Limits memory l,) = _enabledLimits(account);
        uint256 refund = _gasRefund(gasAtStart, overhead, parentFeeShare);
        bytes4 stop = _capStop(account, l, refund);
        if (stop != bytes4(0)) _revertWith(stop);
        _count(account, l, refund);
        if (account.balance < refund) revert CannotPayGas();
        _exec(account, operator, refund, "");
        emit FailedTradeCharged(account, refund);
    }

    /// @notice One trade of a `tradeMany`. Only the guard itself calls it, so that each trade reverts alone.
    function tradeFor(
        address account,
        IVenueAdapter venue,
        bytes calldata params,
        address operator,
        uint256 parentFeeShare,
        uint256 overhead
    ) external returns (int256 ethDelta) {
        uint256 gasAtStart = gasleft();
        if (msg.sender != address(this)) revert NotSelf();
        return _trade(account, venue, params, operator, gasAtStart, overhead, parentFeeShare);
    }

    function _trade(
        address account,
        IVenueAdapter venue,
        bytes calldata params,
        address operator,
        uint256 gasAtStart,
        uint256 overhead,
        uint256 parentFee
    ) internal returns (int256 ethDelta) {
        (Limits memory l, address holder) = _enabledLimits(account);
        if (!isVenue[address(venue)]) revert NotVenue();
        bool off = l.maxTradeWei == 0 || l.maxDailyWei == 0;
        (uint256 sent, uint256 before, uint256 afterTrade) = _runPlan(account, holder, venue, params, off);

        uint256 spent = afterTrade < before ? before - afterTrade : 0;
        uint256 fee = ((spent > 0 ? spent : afterTrade - before) * feeBps) / 10_000;
        if (afterTrade < fee) revert CannotPayGas();
        if (fee > 0) _exec(account, treasury, fee, "");
        // Measured after the fee transfer, so the overhead covers only what follows and the transaction's base cost.
        uint256 refund = _gasRefund(gasAtStart, overhead, parentFee);
        if (sent == 0) {
            // A sell always goes through, so an exit is never stuck on a limit; its refund still counts in the day.
            _count(account, l, refund);
        } else {
            // What the calls sent counts against the holder's limits, whatever came back in during the trade.
            // A close whose only ETH is the venue's own charge is no more stuck on a limit than a sell.
            bytes4 stop = off ? bytes4(0) : _capStop(account, l, sent + fee + refund);
            if (stop != bytes4(0) && _exitCost(venue, account, params) < sent) _revertWith(stop);
            _count(account, l, sent + fee + refund);
        }
        if (account.balance < refund) revert CannotPayGas();
        if (refund > 0) _exec(account, operator, refund, "");
        ethDelta = int256(afterTrade) - int256(before);
        emit Traded(account, address(venue), ethDelta, fee, refund);
    }

    /// Runs the venue's calls for the trade from the account and settles its token.
    /// @return sent The ETH the calls sent from the account: the only ETH that leaves it during the trade.
    /// @return before The account's ETH before the calls.
    /// @return afterTrade The account's ETH after them.
    function _runPlan(address account, address holder, IVenueAdapter venue, bytes calldata params, bool off)
        internal
        returns (uint256 sent, uint256 before, uint256 afterTrade)
    {
        (IVenueAdapter.Call[] memory calls, IVenueAdapter.Route memory route) = venue.plan(account, params);
        uint256 tokensBefore = _tokenBalance(route.token, account);
        before = account.balance;
        for (uint256 i = 0; i < calls.length; i++) {
            IVenueAdapter.Call memory c = calls[i];
            if (c.target == account || c.target == address(this)) revert ForbiddenTarget();
            sent += c.value;
            _exec(account, c.target, c.value, c.data);
        }
        afterTrade = account.balance;
        // Zero limits: only a trade that sends no ETH and brings some in, or a close whose only ETH is the venue's own charge.
        if (off && (sent == 0 ? afterTrade <= before : _exitCost(venue, account, params) < sent)) revert NotEnabled();
        // The fee is a share of what a sale brings in: the account must keep it until the fee is taken.
        if (sent == 0 && _receiveOverride(account, holder)) revert ReceiveOverride();
        _settleTokens(account, holder, route, tokensBefore);
    }

    // ── Venues ──────────────────────────────────────────────────────────

    function addVenue(address venue) external onlyAdmin {
        isVenue[venue] = true;
        emit VenueAdded(venue);
    }

    function removeVenue(address venue) external adminOrGuardian {
        isVenue[venue] = false;
        emit VenueRemoved(venue);
    }

    // ── Admin ───────────────────────────────────────────────────────────

    function setOperator(address operator, bool enabled) external onlyAdmin {
        isOperator[operator] = enabled;
        emit OperatorSet(operator, enabled);
    }

    /// @notice Removes an operator. The admin or the guardian.
    function removeOperator(address operator) external adminOrGuardian {
        isOperator[operator] = false;
        emit OperatorSet(operator, false);
    }

    function setPaused(bool p) external onlyAdmin {
        paused = p;
        emit PausedSet(p);
    }

    /// @notice Pauses every operator call. The admin or the guardian; only the admin ends a pause (`setPaused`).
    function pause() external adminOrGuardian {
        paused = true;
        emit PausedSet(true);
    }

    function setFee(uint16 feeBps_) external onlyAdmin {
        if (feeBps_ > MAX_FEE_BPS) revert FeeTooHigh();
        feeBps = feeBps_;
        emit FeeSet(feeBps_);
    }

    /// @notice Sets the Spinner collection whose accounts the guard trades for. Accounts of the
    /// previous collection stop trading at once; their settings stay unused.
    function setCollection(address collection_) external onlyAdmin {
        if (collection_ == address(0)) revert ZeroCollection();
        collection = collection_;
        emit CollectionSet(collection_);
    }

    function setTreasury(address treasury_) external onlyAdmin {
        treasury = treasury_;
        emit TreasurySet(treasury_);
    }

    function setGasCaps(uint256 maxGasPrice_, uint256 maxGasRefund_) external onlyAdmin {
        maxGasPrice = maxGasPrice_;
        maxGasRefund = maxGasRefund_;
        emit GasCapsSet(maxGasPrice_, maxGasRefund_);
    }

    function setGasOverhead(uint32 gasOverhead_, uint32 batchGasOverhead_) external onlyAdmin {
        gasOverhead = gasOverhead_;
        batchGasOverhead = batchGasOverhead_;
        emit GasOverheadSet(gasOverhead_, batchGasOverhead_);
    }

    function setTradeGasLimit(uint256 tradeGasLimit_) external onlyAdmin {
        tradeGasLimit = tradeGasLimit_;
        emit TradeGasLimitSet(tradeGasLimit_);
    }

    /// @notice Sets the address whose signature each trade needs with the operator's; zero for none.
    function setCosigner(address cosigner_) external onlyAdmin {
        cosigner = cosigner_;
        emit CosignerSet(cosigner_);
    }

    /// @notice Sets the address that can pause, and remove a venue or an operator; zero for none.
    function setGuardian(address guardian_) external onlyAdmin {
        guardian = guardian_;
        emit GuardianSet(guardian_);
    }

    function setAdmin(address admin_) external onlyAdmin {
        admin = admin_;
        emit AdminSet(admin_);
    }

    function _authorizeWithdraw(address) internal view override {
        if (msg.sender != admin) revert NotAdmin();
    }

    /// Withdrawals go to the treasury that takes the fees.
    function _withdrawTo() internal view override returns (address payable) {
        return payable(treasury);
    }

    // ── Internal ────────────────────────────────────────────────────────

    /// The Spinner behind `account`, a genuine spinner account: its root holder and token id.
    function _spinner(address account) internal view returns (address holder, uint256 tokenId) {
        if (account.code.length == 0) revert NotSpinBot();
        uint256 chainId;
        address tokenContract;
        (chainId, tokenContract, tokenId) = IERC6551Account(account).token();
        // `token()` is the account's claim; the registry address check makes it true.
        if (chainId != block.chainid || tokenContract != collection) revert NotSpinBot();
        if (registry.account(accountImplementation, bytes32(0), chainId, tokenContract, tokenId) != account) {
            revert NotSpinBot();
        }
        holder = RootHolder.find(IRootHolderRegistry(address(registry)), accountImplementation, tokenContract, tokenId);
    }

    /// The Spinner's holder, who is the caller.
    function _holderCalling(address account) internal view returns (address holder) {
        (holder,) = _spinner(account);
        if (holder != msg.sender || holder == address(0)) revert NotOwner();
    }

    /// The limits the Spinner's holder set, if the bot is on. Moves the account from the predecessor first.
    function _enabledLimits(address account) internal returns (Limits memory l, address holder) {
        uint256 tokenId;
        (holder, tokenId) = _spinner(account);
        if (!ISpinners(collection).isActive(tokenId)) revert NotActive();
        _move(account, holder);
        Settings storage s = _settings[account][holder];
        l = Limits(s.maxTradeWei, s.maxDailyWei, s.expiresAt);
        if (block.timestamp >= l.expiresAt) revert NotEnabled();
    }

    /// Once for each account and holder: the predecessor must have no permission on the account; then the
    /// holder's limits there (unless set here) and the day's count there are kept here.
    function _move(address account, address holder) internal {
        Settings storage s = _settings[account][holder];
        if (s.moved) return;
        IGuardState old = predecessor;
        if (address(old) != address(0)) {
            if (IAccountPermissions(account).permissions(holder, address(old))) revert PredecessorPermitted();
            if (!s.configured) {
                (uint128 maxTradeWei, uint128 maxDailyWei, uint64 expiresAt) = old.limits(account, holder);
                s.maxTradeWei = maxTradeWei;
                s.maxDailyWei = maxDailyWei;
                s.expiresAt = expiresAt;
                s.configured = true;
                emit Configured(account, holder, Limits(maxTradeWei, maxDailyWei, expiresAt));
            }
            if (_spend[account].at == 0) {
                // The predecessor counts by the UTC day: what it counted today is the level here now.
                (uint64 day, uint192 spentWei) = old.spend(account);
                if (day == block.timestamp / 1 days && spentWei != 0) _spend[account] = Spend(uint64(block.timestamp), spentWei);
            }
        }
        s.moved = true;
        emit Moved(account, holder);
    }

    /// The account's credit for `token` on `route`, with the predecessor's read into it the first time.
    function _creditOf(address account, address token, bytes32 route) internal returns (Credit storage c) {
        c = _credit[account][token][route];
        if (c.imported) return c;
        c.imported = true;
        if (address(predecessor) == address(0)) return c;
        uint256 old = predecessor.credit(account, token, route);
        if (old == 0) return c;
        c.amount = _uint248(uint256(c.amount) + old);
        tokenCredit[account][token] += old;
        emit CreditImported(account, token, route, old);
    }

    /// The operator's gas so far plus `overhead`, at the capped gas price, plus `parentFee`; at most `maxGasRefund`.
    function _gasRefund(uint256 gasAtStart, uint256 overhead, uint256 parentFee) internal view returns (uint256 refund) {
        uint256 price = tx.gasprice < maxGasPrice ? tx.gasprice : maxGasPrice;
        refund = (gasAtStart - gasleft() + overhead) * price + parentFee;
        if (refund > maxGasRefund) refund = maxGasRefund;
    }

    /// The parent-chain data fee of this transaction on an Arbitrum chain; zero elsewhere. The call's gas is capped:
    /// where the precompile is not native, its address holds an invalid opcode, which uses all the gas it is given.
    function _parentChainFee() internal view returns (uint256) {
        (bool ok, bytes memory data) =
            ARB_GAS_INFO.staticcall{gas: 30_000}(abi.encodeWithSignature("getCurrentTxL1GasFees()"));
        return ok && data.length == 32 ? abi.decode(data, (uint256)) : 0;
    }

    /// The error that stops `outWei` under the caps; zero when it fits.
    function _capStop(address account, Limits memory l, uint256 outWei) internal view returns (bytes4) {
        if (outWei > l.maxTradeWei) return OverTradeLimit.selector;
        if (levelNow(account, l.maxDailyWei) + outWei > l.maxDailyWei) return OverDailyLimit.selector;
        return bytes4(0);
    }

    /// Adds `outWei` to the day's level.
    function _count(address account, Limits memory l, uint256 outWei) internal {
        if (outWei == 0) return;
        uint256 level = levelNow(account, l.maxDailyWei) + outWei;
        if (level > type(uint192).max) revert AmountTooLarge();
        _spend[account] = Spend(uint64(block.timestamp), uint192(level));
    }

    /// Whether the trade has the co-signer's signature, unused and in time; uses its number. True without a co-signer.
    function _cosigned(Trade calldata t) internal returns (bool) {
        address signer = cosigner;
        if (signer == address(0)) return true;
        if (block.timestamp > t.deadline) return false;
        uint256 word = _usedNonces[t.nonce >> 8];
        uint256 bit = 1 << (t.nonce & 0xff);
        if (word & bit != 0) return false;
        (address recovered, ECDSA.RecoverError err,) =
            ECDSA.tryRecover(tradeDigest(t.account, t.venue, t.params, t.nonce, t.deadline), t.signature);
        if (err != ECDSA.RecoverError.NoError || recovered != signer) return false;
        _usedNonces[t.nonce >> 8] = word | bit;
        return true;
    }

    /// What the venue says a close may send as its own charge; zero for a venue that says nothing.
    function _exitCost(IVenueAdapter venue, address account, bytes calldata params) internal view returns (uint256) {
        (bool ok, bytes memory data) =
            address(venue).staticcall{gas: 500_000}(abi.encodeCall(IVenueExit.exitCost, (account, params)));
        return ok && data.length == 32 ? abi.decode(data, (uint256)) : 0;
    }

    /// Whether the holder has set code to run when the account receives ETH (Tokenbound's `overrides`).
    function _receiveOverride(address account, address holder) internal view returns (bool) {
        (bool ok, bytes memory data) =
            account.staticcall(abi.encodeWithSignature("overrides(address,bytes4)", holder, bytes4(0)));
        return ok && data.length == 32 && abi.decode(data, (uint256)) != 0;
    }

    /// Calls this contract with at most `gasLimit` gas; returns whether it went through and at most
    /// MAX_REASON_BYTES of its revert data (a longer one would cost the batch its memory).
    function _callSelf(bytes memory data, uint256 gasLimit) internal returns (bool ok, bytes memory reason) {
        uint256 max = MAX_REASON_BYTES;
        assembly ("memory-safe") {
            ok := call(gasLimit, address(), 0, add(data, 32), mload(data), 0, 0)
            let n := returndatasize()
            if gt(n, max) { n := max }
            reason := mload(0x40)
            mstore(reason, n)
            returndatacopy(add(reason, 32), 0, n)
            mstore(0x40, add(add(reason, 32), and(add(n, 31), not(31))))
        }
        if (ok) reason = "";
    }

    /// Credits the tokens that came in to the route, or takes the tokens that left from its credit. Tokens leave
    /// through a route that is not open as far as the route's credit goes or, when the holder allows every route,
    /// as far as the token's credit over all routes goes; never further than that credit over all routes.
    function _settleTokens(address account, address holder, IVenueAdapter.Route memory route, uint256 tokensBefore) internal {
        if (route.token == address(0)) return;
        uint256 tokensAfter = _tokenBalance(route.token, account);
        if (tokensAfter > tokensBefore) {
            uint256 came = tokensAfter - tokensBefore;
            Credit storage c = _creditOf(account, route.token, route.id);
            c.amount = _uint248(uint256(c.amount) + came);
            tokenCredit[account][route.token] += came;
        } else if (tokensAfter < tokensBefore) {
            uint256 used = tokensBefore - tokensAfter;
            if (!route.open) {
                Credit storage c = _creditOf(account, route.token, route.id);
                uint256 left = c.amount;
                if (_settings[account][holder].anyRoute) {
                    c.amount = left > used ? uint248(left - used) : 0;
                } else {
                    if (used > left) revert NoCredit();
                    c.amount = uint248(left - used);
                }
                if (used > tokenCredit[account][route.token]) revert NoCredit();
            }
            uint256 total = tokenCredit[account][route.token];
            tokenCredit[account][route.token] = total > used ? total - used : 0;
        }
    }

    /// `account`'s balance of `token`; zero for no token, or a token that is not deployed yet (a launch's).
    function _tokenBalance(address token, address account) internal view returns (uint256) {
        if (token == address(0) || token.code.length == 0) return 0;
        (bool ok, bytes memory data) = token.staticcall(abi.encodeWithSignature("balanceOf(address)", account));
        return ok && data.length >= 32 ? abi.decode(data, (uint256)) : 0;
    }

    function _exec(address account, address to, uint256 value, bytes memory data) internal {
        IERC6551Executable(account).execute(to, value, data, 0);
    }

    function _uint248(uint256 x) internal pure returns (uint248) {
        if (x > type(uint248).max) revert AmountTooLarge();
        return uint248(x);
    }

    function _revertWith(bytes4 selector) internal pure {
        assembly ("memory-safe") {
            mstore(0, selector)
            revert(0, 4)
        }
    }
}
