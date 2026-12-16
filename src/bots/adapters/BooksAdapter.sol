// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IVenueAdapter} from "../IVenueAdapter.sol";
import {Routes} from "../Routes.sol";
import {UniswapAdapter} from "./UniswapAdapter.sol";
import {Withdrawable} from "../../utils/Withdrawable.sol";

interface IBooksFactory {
    function bookOf(uint256 id) external view returns (address bookToken, address tba, address operatorNft);
    function quoteOf(uint256 id) external view returns (address);
    function bondedAt(uint256 id) external view returns (uint256);
    function settled(uint256 id) external view returns (bool);
    function lockedPool(uint256 id) external view returns (address);
    function lockerOf(uint256 id) external view returns (address);
    function lockIdOf(uint256 id) external view returns (uint256);
    function pad() external view returns (address);
    function settler() external view returns (address);
    function weth() external view returns (address);
}

interface IBooksPad {
    function buyEth(uint256 bookId, uint256 minTokensOut, address recipient) external payable returns (uint256);
    function sellEth(uint256 bookId, uint256 tokensIn, uint256 minQuoteOut, address recipient)
        external
        returns (uint256);
    function lockerV4() external view returns (address);
}

/// A Uniswap V4 pool's key, field for field.
struct BooksPoolKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

interface IBooksLockerV4 {
    function poolKeyOf(uint256 lockId) external view returns (BooksPoolKey memory);
}

interface IBooksRouter {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

interface IBooksPermit2 {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

interface IBooksSettler {
    function redeem(uint256 bookId, uint256 amount) external returns (uint256);
    function settleAssetFor(uint256 bookId) external view returns (address);
    function holderPotOf(uint256 bookId) external view returns (uint256);
    function circulatingOf(uint256 bookId) external view returns (uint256);
}

interface IBooksPool {
    function fee() external view returns (uint24);
}

interface IBooksV3Factory {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address);
}

interface IBooksWeth {
    function withdraw(uint256 amount) external;
}

interface IBooksToken {
    function approve(address spender, uint256 amount) external returns (bool);
    function allowance(address owner, address spender) external view returns (uint256);
}

/**
 * @title BooksAdapter
 * @notice Trades of a Book's token on one Trader Book factory, for Books whose pair is wrapped
 * ETH: a buy in the Book's raise, a sale back to it, a swap in the Book's own Uniswap V3 pool
 * once it is bonded, and the redemption of the token once the Book is settled.
 *
 * params = abi.encode(Params)
 *
 * The pad, the settler and the Book's token are read from the factory for the Book's id; no
 * address comes from the params. A Book whose pair is another token is refused.
 *
 * - BUY: `amountIn` of ETH goes to the raise as value; the tokens go to the account, at least
 *   `minOut`. The raise returns to the account what is above its target.
 * - SELL_BACK: `amountIn` of the token goes back to the raise; ETH comes to the account, at least
 *   `minOut`.
 * - SWAP: an exact-input swap between ETH and the token in the pool the Book's liquidity is
 *   locked in. `buy` gives the direction. For a Book locked on Uniswap V3, that pool must be the
 *   V3 factory's pool of the token and wrapped ETH at the pool's own fee, and the calls are the
 *   UniswapAdapter's for it. For a Book locked by the pad's V4 locker, the pool is the one whose
 *   key the locker gives for the Book's lock: it must be a pool of the token and wrapped ETH with
 *   no hook, in the configured pool manager; ETH is wrapped before the swap and unwrapped after
 *   it, through the Universal Router. Refused before the Book is bonded and once it is settled:
 *   a settlement releases the locked liquidity, and the token then leaves by REDEEM.
 * - REDEEM: `amountIn` of the token is redeemed at the settler; the wrapped ETH it pays is
 *   unwrapped, so ETH comes to the account. It pays the share of the settler's pot as it is at
 *   the trade. Refused when it would pay less than `minOut`.
 *
 * Every action of a Book has one route (`Routes.book`), which is not open: only tokens credited
 * on it are sold or redeemed. Approvals are exact and reset to zero in the same plan. `minOut` is
 * the caller's bound on every action.
 *
 * Amounts the pad credits to an account outside a trade (its `claimable`) are not claimed by this
 * adapter.
 *
 * The admin can withdraw any ETH or ERC-20 tokens sent to this contract, to the treasury it
 * sets (`setTreasury`) only.
 */
contract BooksAdapter is IVenueAdapter, Withdrawable {
    uint8 public constant BUY = 0;
    uint8 public constant SELL_BACK = 1;
    uint8 public constant SWAP = 2;
    uint8 public constant REDEEM = 3;

    struct Params {
        uint8 action;
        uint256 bookId;
        /// SWAP only: ETH for the token when true, the token for ETH when false.
        bool buy;
        uint256 amountIn;
        uint256 minOut;
    }

    IBooksFactory public immutable factory;
    /// The factory's wrapped ETH.
    address public immutable weth;
    /// The adapter whose calls a SWAP uses.
    UniswapAdapter public immutable uniswap;
    /// The Uniswap V3 factory a Book's V3 pool must be from.
    IBooksV3Factory public immutable v3Factory;
    /// The Uniswap V4 pool manager a Book's V4 pool must be in.
    address public immutable poolManager;
    /// The UniswapAdapter's Universal Router and Permit2.
    address public immutable router;
    address public immutable permit2;

    struct PathKey {
        address intermediateCurrency;
        uint24 fee;
        int24 tickSpacing;
        address hooks;
        bytes hookData;
    }

    struct ExactInputParams {
        address currencyIn;
        PathKey[] path;
        uint256[] minHopPriceX36;
        uint128 amountIn;
        uint128 amountOutMinimum;
    }

    /// Universal Router commands.
    uint8 private constant WRAP_ETH = 0x0b;
    uint8 private constant UNWRAP_WETH = 0x0c;
    uint8 private constant V4_SWAP = 0x10;
    /// V4 router actions.
    uint8 private constant SWAP_EXACT_IN = 0x07;
    uint8 private constant SETTLE = 0x0b;
    uint8 private constant SETTLE_ALL = 0x0c;
    uint8 private constant TAKE = 0x0e;
    uint8 private constant TAKE_ALL = 0x0f;
    /// The router itself, as a recipient; all it holds, as an amount; all that is owed, as an amount.
    address private constant ADDRESS_THIS = address(2);
    uint256 private constant CONTRACT_BALANCE = 1 << 255;
    uint128 private constant OPEN_DELTA = 0;

    address public admin;
    /// Where withdrawals go (the admin sets it; none until then).
    address payable public treasury;

    error NotAdmin();
    error NoTreasury();
    error UnknownAction();
    error NotEthBook();
    error NotBonded();
    error BookSettled();
    error NotBookPool();
    error BelowMinOut();
    error WethMismatch();
    error AmountTooLarge();

    event AdminSet(address admin);
    event TreasurySet(address treasury);

    constructor(
        IBooksFactory factory_,
        UniswapAdapter uniswap_,
        IBooksV3Factory v3Factory_,
        address poolManager_,
        address admin_
    ) {
        factory = factory_;
        weth = factory_.weth();
        if (uniswap_.weth() != weth) revert WethMismatch();
        uniswap = uniswap_;
        router = uniswap_.router();
        permit2 = uniswap_.permit2();
        v3Factory = v3Factory_;
        poolManager = poolManager_;
        admin = admin_;
        emit AdminSet(admin_);
    }

    function setAdmin(address admin_) external {
        if (msg.sender != admin) revert NotAdmin();
        admin = admin_;
        emit AdminSet(admin_);
    }

    function setTreasury(address payable treasury_) external {
        if (msg.sender != admin) revert NotAdmin();
        treasury = treasury_;
        emit TreasurySet(treasury_);
    }

    function _authorizeWithdraw(address) internal view override {
        if (msg.sender != admin) revert NotAdmin();
    }

    function _withdrawTo() internal view override returns (address payable) {
        if (treasury == address(0)) revert NoTreasury();
        return treasury;
    }

    function plan(address account, bytes calldata params)
        external
        view
        returns (Call[] memory calls, Route memory route)
    {
        Params memory p = abi.decode(params, (Params));
        // Reverts for an id the factory does not know.
        (address token,,) = factory.bookOf(p.bookId);
        if (factory.quoteOf(p.bookId) != weth) revert NotEthBook();
        route = Route(token, Routes.book(address(factory), p.bookId), false);

        if (p.action == BUY) {
            calls = new Call[](1);
            calls[0] = Call(factory.pad(), p.amountIn, abi.encodeCall(IBooksPad.buyEth, (p.bookId, p.minOut, account)));
        } else if (p.action == SELL_BACK) {
            address pad = factory.pad();
            calls = new Call[](3);
            calls[0] = Call(token, 0, abi.encodeCall(IBooksToken.approve, (pad, p.amountIn)));
            calls[1] = Call(pad, 0, abi.encodeCall(IBooksPad.sellEth, (p.bookId, p.amountIn, p.minOut, account)));
            calls[2] = Call(token, 0, abi.encodeCall(IBooksToken.approve, (pad, 0)));
        } else if (p.action == SWAP) {
            if (factory.bondedAt(p.bookId) == 0) revert NotBonded();
            if (factory.settled(p.bookId)) revert BookSettled();
            address locker = factory.lockerOf(p.bookId);
            address v4Locker = IBooksPad(factory.pad()).lockerV4();
            if (v4Locker != address(0) && locker == v4Locker) {
                calls = _swapV4(account, p, token, IBooksLockerV4(locker));
            } else {
                (calls,) = uniswap.plan(account, abi.encode(_swapV3(p, token)));
            }
        } else if (p.action == REDEEM) {
            calls = _redeem(p, token);
        } else {
            revert UnknownAction();
        }
    }

    /// The UniswapAdapter's params for a swap in the Book's own pool: the V3 factory's pool of the token and wrapped ETH.
    function _swapV3(Params memory p, address token) private view returns (UniswapAdapter.Params memory u) {
        address pool = factory.lockedPool(p.bookId);
        if (pool.code.length == 0) revert NotBookPool();
        try IBooksPool(pool).fee() returns (uint24 fee) {
            u.fee = fee;
        } catch {
            revert NotBookPool();
        }
        // The pool the router trades in for this token, wrapped ETH and fee is the recorded one.
        if (v3Factory.getPool(token, weth, u.fee) != pool) revert NotBookPool();
        u.buy = p.buy;
        u.token = token;
        u.amountIn = p.amountIn;
        u.minOut = p.minOut;
    }

    /// A swap in the Book's own V4 pool, through the Universal Router: the pool of the token and wrapped ETH the
    /// locker records for the Book's lock, with no hook.
    function _swapV4(address account, Params memory p, address token, IBooksLockerV4 locker)
        private
        view
        returns (Call[] memory calls)
    {
        if (factory.lockedPool(p.bookId) != poolManager) revert NotBookPool();
        BooksPoolKey memory key = locker.poolKeyOf(factory.lockIdOf(p.bookId));
        (address c0, address c1) = token < weth ? (token, weth) : (weth, token);
        if (key.currency0 != c0 || key.currency1 != c1 || key.hooks != address(0)) revert NotBookPool();
        if (p.amountIn > type(uint128).max || p.minOut > type(uint128).max) revert AmountTooLarge();

        PathKey[] memory path = new PathKey[](1);
        bytes[] memory a = new bytes[](3);
        bytes[] memory inputs;
        if (p.buy) {
            // The ETH is wrapped into the router, the pool is paid from it, and the tokens go to the account;
            // wrapped ETH the swap did not take comes back to the account as ETH.
            path[0] = PathKey(token, key.fee, key.tickSpacing, address(0), "");
            a[0] = abi.encode(weth, CONTRACT_BALANCE, false);
            a[1] = abi.encode(ExactInputParams(weth, path, new uint256[](0), OPEN_DELTA, uint128(p.minOut)));
            a[2] = abi.encode(token, p.minOut);
            inputs = new bytes[](3);
            inputs[0] = abi.encode(ADDRESS_THIS, p.amountIn);
            inputs[1] = abi.encode(abi.encodePacked(SETTLE, SWAP_EXACT_IN, TAKE_ALL), a);
            inputs[2] = abi.encode(account, uint256(0));
            calls = new Call[](1);
            calls[0] = Call(
                router,
                p.amountIn,
                abi.encodeCall(
                    IBooksRouter.execute, (abi.encodePacked(WRAP_ETH, V4_SWAP, UNWRAP_WETH), inputs, block.timestamp)
                )
            );
            return calls;
        }
        // The tokens are paid from the account through Permit2, the wrapped ETH stays in the router, and it is
        // unwrapped to the account: at least `minOut`.
        path[0] = PathKey(weth, key.fee, key.tickSpacing, address(0), "");
        a[0] = abi.encode(ExactInputParams(token, path, new uint256[](0), uint128(p.amountIn), 0));
        a[1] = abi.encode(token, p.amountIn);
        a[2] = abi.encode(weth, ADDRESS_THIS, uint256(OPEN_DELTA));
        inputs = new bytes[](2);
        inputs[0] = abi.encode(abi.encodePacked(SWAP_EXACT_IN, SETTLE_ALL, TAKE), a);
        inputs[1] = abi.encode(account, p.minOut);
        // An account that already allows Permit2 the whole supply keeps that allowance.
        bool maxed = IBooksToken(token).allowance(account, permit2) == type(uint256).max;
        calls = new Call[](maxed ? 3 : 5);
        uint256 i;
        if (!maxed) calls[i++] = Call(token, 0, abi.encodeCall(IBooksToken.approve, (permit2, p.amountIn)));
        calls[i++] = Call(
            permit2,
            0,
            // Checked above: the amount fits 128 bits.
            abi.encodeCall(IBooksPermit2.approve, (token, router, uint160(p.amountIn), uint48(block.timestamp)))
        );
        calls[i++] = Call(
            router,
            0,
            abi.encodeCall(IBooksRouter.execute, (abi.encodePacked(V4_SWAP, UNWRAP_WETH), inputs, block.timestamp))
        );
        calls[i++] = Call(permit2, 0, abi.encodeCall(IBooksPermit2.approve, (token, router, 0, 0)));
        if (!maxed) calls[i] = Call(token, 0, abi.encodeCall(IBooksToken.approve, (permit2, 0)));
    }

    /// The redemption of `amountIn` of the token, and the unwrap of the wrapped ETH it pays.
    function _redeem(Params memory p, address token) private view returns (Call[] memory calls) {
        IBooksSettler settler = IBooksSettler(factory.settler());
        if (settler.settleAssetFor(p.bookId) != weth) revert NotEthBook();
        uint256 circulating = settler.circulatingOf(p.bookId);
        uint256 pot = settler.holderPotOf(p.bookId);
        // As the settler works it out: the last redeemer takes what is left of the pot.
        uint256 payout = circulating == 0 ? 0 : p.amountIn == circulating ? pot : (pot * p.amountIn) / circulating;
        if (payout < p.minOut || payout == 0) revert BelowMinOut();
        calls = new Call[](4);
        calls[0] = Call(token, 0, abi.encodeCall(IBooksToken.approve, (address(settler), p.amountIn)));
        calls[1] = Call(address(settler), 0, abi.encodeCall(IBooksSettler.redeem, (p.bookId, p.amountIn)));
        calls[2] = Call(token, 0, abi.encodeCall(IBooksToken.approve, (address(settler), 0)));
        calls[3] = Call(weth, 0, abi.encodeCall(IBooksWeth.withdraw, (payout)));
    }
}
