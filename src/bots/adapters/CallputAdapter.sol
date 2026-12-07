// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IVenueAdapter} from "../IVenueAdapter.sol";
import {IVenueExit} from "../IVenueExit.sol";
import {AdminWithdrawable} from "../../utils/Withdrawable.sol";
import {CallputClaims} from "./CallputClaims.sol";
import {UniswapAdapter} from "./UniswapAdapter.sol";

interface IERC20Approval {
    function approve(address spender, uint256 amount) external returns (bool);
}

interface IOptionsToken {
    function setApprovalForAll(address operator, bool approved) external;
}

interface ICallputPositionManager {
    function executionFee() external view returns (uint256);

    function createOpenPosition(
        uint16 underlyingAssetIndex,
        uint8 length,
        bool[4] calldata isBuys,
        bytes32[4] calldata optionIds,
        bool[4] calldata isCalls,
        uint256 minSize,
        address[] calldata path,
        uint256 amountIn,
        uint256 minOutWhenSwap,
        address leadTrader
    ) external payable returns (bytes32);

    function createClosePosition(
        uint16 underlyingAssetIndex,
        uint256 optionTokenId,
        uint256 size,
        address[] calldata path,
        uint256 minAmountOut,
        uint256 minOutWhenSwap,
        bool withdrawNAT
    ) external payable returns (bytes32);

    function openPositionRequests(bytes32 key)
        external
        view
        returns (
            address account,
            uint16 underlyingAssetIndex,
            uint40 expiry,
            uint256 optionTokenId,
            uint256 minSize,
            uint256 amountIn,
            uint256 minOutWhenSwap,
            bool isDepositedInNAT,
            uint40 blockTime,
            uint8 status,
            uint256 sizeOut,
            uint256 executionPrice,
            uint40 processBlockTime
        );

    function closePositionRequests(bytes32 key)
        external
        view
        returns (
            address account,
            uint16 underlyingAssetIndex,
            uint40 expiry,
            uint256 optionTokenId,
            uint256 size,
            uint256 minAmountOut,
            uint256 minOutWhenSwap,
            bool withdrawNAT,
            uint40 blockTime,
            uint8 status,
            uint256 amountOut,
            uint256 executionPrice,
            uint40 processBlockTime
        );

    function getOpenPositionRequestPath(bytes32 key) external view returns (address[] memory);

    function getClosePositionRequestPath(bytes32 key) external view returns (address[] memory);
}

interface ICallputSettleManager {
    function settlePosition(
        address[] calldata path,
        uint16 underlyingAssetIndex,
        uint256 optionTokenId,
        uint256 minOutWhenSwap,
        bool withdrawNAT
    ) external payable;
}

interface ICallputPriceFeed {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80, int256 answer, uint256, uint256 updatedAt, uint80);
}

interface ICallputTokenDecimals {
    function decimals() external view returns (uint8);
    function balanceOf(address account) external view returns (uint256);
}

interface ICallputGuardCredit {
    function credit(address account, address token, bytes32 route) external view returns (uint256);
}

/**
 * @title CallputAdapter
 * @notice Buys, sells and settles option spreads on Callput from a Spinner's token-bound account,
 * paid in the dollar token.
 *
 * params = abi.encode(Params)
 *
 * Open: the account approves `amountIn` of the dollar token to Callput's controller, asks the
 * position manager for a spread of two options (the first bought, the second sold) with the
 * request fee as value, and sets the approval to zero. The two options are of `asset`, of the
 * same expiry and kind, and the first is the nearer to the money: a call with the lower strike,
 * a put with the higher. An option's id holds its asset, expiry and strike and nothing else.
 * `minSize` is not zero. Callput fills or cancels the request later, in a
 * transaction of its own.
 *
 * Close: the account lets the controller move its option tokens, asks the position manager to
 * sell `size` of `optionTokenId` for at least `minAmountOut` of the dollar token, with the
 * request fee as value, and takes the permission back. Callput pays or cancels later, in a
 * transaction of its own.
 *
 * Settle: after the expiry, the account lets the controller move its option tokens, settles
 * `optionTokenId` with the settle manager, and takes the permission back. What the option pays
 * arrives in the same transaction, in the dollar token.
 *
 * Home: sells for ETH the dollar token that Callput paid the account for one request, outside a
 * trade: what a filled close paid (`open` false), or what a cancelled open gave back (`open`
 * true). The request is read from the position manager: it is the account's, in that state, its
 * path is the dollar token alone (so it was paid in that token, not in ETH or another token), and
 * the amount is the request's own. The first call marks the request in CallputClaims, which
 * allows it once. The sale is the one UniswapAdapter plans for the dollar token's pool, for at
 * least `minEthOut` and at least the floor: the amount's value in ETH by the two price feeds (the
 * dollar token's and ETH's, in USD), less `maxSlippageBps`. An answer older than `maxFeedAge`
 * stops the sale; with `maxSlippageBps` at 10,000 there is no floor and no feed is read. The
 * account must still hold the amount over the dollar token it holds a credit for on `route`
 * (what the bot bought and has not spent), so that the sale is of what Callput paid.
 *
 * `route` is the one route (see `Routes`) whose credit the guard takes the dollar token from on
 * an open, and gives it to on a settle: the route the bot buys and sells the dollar token
 * through. A close and a home name no token to the guard. A close's only ETH is Callput's request
 * fee, which `exitCost` names (`IVenueExit`).
 *
 * The admin sets the route, the dollar token's pool fee, the floor's two settings, and each asset's
 * option token (an asset with none cannot be traded), and can withdraw any ETH or ERC-20 tokens sent to this contract, to
 * the treasury it sets only.
 */
contract CallputAdapter is IVenueAdapter, IVenueExit, AdminWithdrawable {
    enum Action {
        Open,
        Close,
        Settle,
        Home
    }

    struct Params {
        Action action;
        uint16 asset;
        /// Open: the option bought and the option sold, and their kind.
        bytes32 longId;
        bytes32 shortId;
        bool isCall;
        /// Open: the dollar token paid, and the least size the request accepts.
        uint256 amountIn;
        uint256 minSize;
        /// Close and settle: the position.
        uint256 optionTokenId;
        /// Close: how much of it, and the least the request accepts for it.
        uint256 size;
        uint256 minAmountOut;
        /// Home: the request, whether it was an open, and the least ETH the sale accepts.
        bytes32 key;
        bool open;
        uint256 minEthOut;
    }

    /// Callput's request states.
    uint8 private constant CANCELLED = 1;
    uint8 private constant EXECUTED = 2;

    ICallputPositionManager public immutable positionManager;
    ICallputSettleManager public immutable settleManager;
    /// What takes the dollar token on an open and moves the option tokens on a close and a settle.
    address public immutable controller;
    /// The dollar token on this chain.
    address public immutable token;
    CallputClaims public immutable claims;
    /// Plans the sale of the dollar token for ETH.
    UniswapAdapter public immutable swapper;
    /// The USD price feeds of ETH and of the dollar token, for the floor of a home's sale.
    ICallputPriceFeed public immutable ethUsd;
    ICallputPriceFeed public immutable tokenUsd;
    uint8 internal immutable tokenDecimals;

    /// The route of the dollar token's credit.
    bytes32 public route;
    /// The fee tier of the dollar token's Uniswap V3 pool against ETH.
    uint24 public swapFee;
    /// The most a home's sale gives up against the feeds' price, in basis points; 10,000 for no floor.
    uint16 public maxSlippageBps;
    /// The oldest feed answer the floor accepts, in seconds.
    uint32 public maxFeedAge;
    /// asset index => its option token; zero for an asset that cannot be traded.
    mapping(uint16 => address) public optionToken;

    event RouteSet(bytes32 route);
    event SwapFeeSet(uint24 swapFee);
    event AssetSet(uint16 indexed asset, address optionToken);
    event HomeFloorSet(uint16 maxSlippageBps, uint32 maxFeedAge);

    error UnknownAsset();
    error NotASpread();
    error ZeroAmount();
    error NotTheAccounts();
    error NotPaid();
    error NotTheToken();
    error SlippageOverAll();
    error StaleFeed();
    error PayoutNotHeld();

    constructor(
        ICallputPositionManager positionManager_,
        ICallputSettleManager settleManager_,
        address controller_,
        address token_,
        CallputClaims claims_,
        UniswapAdapter swapper_,
        bytes32 route_,
        uint24 swapFee_,
        ICallputPriceFeed ethUsd_,
        ICallputPriceFeed tokenUsd_,
        uint16 maxSlippageBps_,
        uint32 maxFeedAge_
    ) {
        if (maxSlippageBps_ > 10_000) revert SlippageOverAll();
        ethUsd = ethUsd_;
        tokenUsd = tokenUsd_;
        tokenDecimals = ICallputTokenDecimals(token_).decimals();
        maxSlippageBps = maxSlippageBps_;
        maxFeedAge = maxFeedAge_;
        emit HomeFloorSet(maxSlippageBps_, maxFeedAge_);
        positionManager = positionManager_;
        settleManager = settleManager_;
        controller = controller_;
        token = token_;
        claims = claims_;
        swapper = swapper_;
        route = route_;
        swapFee = swapFee_;
        emit RouteSet(route_);
        emit SwapFeeSet(swapFee_);
    }

    function setRoute(bytes32 route_) external {
        if (msg.sender != admin) revert NotAdmin();
        route = route_;
        emit RouteSet(route_);
    }

    function setSwapFee(uint24 swapFee_) external {
        if (msg.sender != admin) revert NotAdmin();
        swapFee = swapFee_;
        emit SwapFeeSet(swapFee_);
    }

    /// @notice Sets the floor of a home's sale: the most it gives up against the feeds' price (10,000 basis
    /// points: no floor), and the oldest feed answer it accepts.
    function setHomeFloor(uint16 maxSlippageBps_, uint32 maxFeedAge_) external {
        if (msg.sender != admin) revert NotAdmin();
        if (maxSlippageBps_ > 10_000) revert SlippageOverAll();
        maxSlippageBps = maxSlippageBps_;
        maxFeedAge = maxFeedAge_;
        emit HomeFloorSet(maxSlippageBps_, maxFeedAge_);
    }

    /// @notice The least ETH a home's sale of `amount` of the dollar token accepts by the feeds; zero with no floor.
    function homeFloor(uint256 amount) public view returns (uint256) {
        uint256 slippage = maxSlippageBps;
        if (slippage >= 10_000) return 0;
        (uint256 eth, uint8 ethDecimals) = _price(ethUsd);
        (uint256 usd, uint8 usdDecimals) = _price(tokenUsd);
        uint256 fair = Math.mulDiv(amount * usd * 10 ** ethDecimals, 1e18, eth * 10 ** usdDecimals * 10 ** tokenDecimals);
        return (fair * (10_000 - slippage)) / 10_000;
    }

    /// @notice A close's only ETH is Callput's request fee; no other trade here is a close with a charge.
    function exitCost(address, bytes calldata params) external view returns (uint256) {
        return abi.decode(params, (Params)).action == Action.Close ? positionManager.executionFee() : 0;
    }

    function _price(ICallputPriceFeed feed) private view returns (uint256, uint8) {
        (, int256 answer,, uint256 updatedAt,) = feed.latestRoundData();
        if (answer <= 0 || updatedAt > block.timestamp || block.timestamp - updatedAt > maxFeedAge) revert StaleFeed();
        return (uint256(answer), feed.decimals());
    }

    /// @notice Sets `asset`'s option token; zero stops trading of the asset.
    function setAsset(uint16 asset, address optionToken_) external {
        if (msg.sender != admin) revert NotAdmin();
        optionToken[asset] = optionToken_;
        emit AssetSet(asset, optionToken_);
    }

    /// @notice The id CallputClaims holds for a request.
    function claimId(bytes32 key, bool open) public view returns (bytes32) {
        return keccak256(abi.encode(positionManager, open, key));
    }

    function plan(address account, bytes calldata params)
        external
        view
        returns (Call[] memory calls, Route memory route_)
    {
        Params memory p = abi.decode(params, (Params));
        if (p.action == Action.Home) return (_home(account, p), route_);

        address options = optionToken[p.asset];
        if (options == address(0)) revert UnknownAsset();
        address[] memory path = new address[](1);
        path[0] = token;
        // A settle makes no request and pays no request fee.
        uint256 fee = p.action == Action.Settle ? 0 : positionManager.executionFee();

        if (p.action == Action.Open) {
            if (p.amountIn == 0 || p.minSize == 0) revert ZeroAmount();
            _checkSpread(p);
            calls = new Call[](3);
            calls[0] = Call(token, 0, abi.encodeCall(IERC20Approval.approve, (controller, p.amountIn)));
            calls[1] = Call(
                address(positionManager),
                fee,
                abi.encodeCall(
                    ICallputPositionManager.createOpenPosition,
                    (
                        p.asset,
                        2,
                        [true, false, false, false],
                        [p.longId, p.shortId, bytes32(0), bytes32(0)],
                        [p.isCall, p.isCall, false, false],
                        p.minSize,
                        path,
                        p.amountIn,
                        0,
                        address(0)
                    )
                )
            );
            calls[2] = Call(token, 0, abi.encodeCall(IERC20Approval.approve, (controller, 0)));
            return (calls, Route(token, route, false));
        }

        // An option token's id starts with its asset's index.
        if (uint16(p.optionTokenId >> 240) != p.asset) revert UnknownAsset();
        calls = new Call[](3);
        calls[0] = Call(options, 0, abi.encodeCall(IOptionsToken.setApprovalForAll, (controller, true)));
        calls[2] = Call(options, 0, abi.encodeCall(IOptionsToken.setApprovalForAll, (controller, false)));
        if (p.action == Action.Close) {
            if (p.size == 0 || p.minAmountOut == 0) revert ZeroAmount();
            calls[1] = Call(
                address(positionManager),
                fee,
                abi.encodeCall(
                    ICallputPositionManager.createClosePosition,
                    (p.asset, p.optionTokenId, p.size, path, p.minAmountOut, 0, false)
                )
            );
            return (calls, route_);
        }
        calls[1] = Call(
            address(settleManager),
            0,
            abi.encodeCall(ICallputSettleManager.settlePosition, (path, p.asset, p.optionTokenId, 0, false))
        );
        return (calls, Route(token, route, false));
    }

    /// The account's credit for the dollar token on `route` with the guard that calls `plan`; zero for a
    /// caller that keeps none.
    function _creditOf(address account) private view returns (uint256) {
        (bool ok, bytes memory data) =
            msg.sender.staticcall(abi.encodeCall(ICallputGuardCredit.credit, (account, token, route)));
        return ok && data.length == 32 ? abi.decode(data, (uint256)) : 0;
    }

    /// An option's id: its asset's index (2 bytes), its expiry (5 bytes), its strike (6 bytes).
    function _checkSpread(Params memory p) private pure {
        uint256 long = uint256(p.longId);
        uint256 short = uint256(p.shortId);
        // The same asset and expiry: the first 7 bytes. Nothing after the strike: the last 19 bytes.
        if (long >> 200 != short >> 200 || uint16(long >> 240) != p.asset) revert NotASpread();
        if (uint152(long) != 0 || uint152(short) != 0) revert NotASpread();
        uint48 longStrike = uint48(long >> 152);
        uint48 shortStrike = uint48(short >> 152);
        if (p.isCall ? longStrike >= shortStrike : longStrike <= shortStrike) revert NotASpread();
    }

    function _home(address account, Params memory p) private view returns (Call[] memory calls) {
        if (p.minEthOut == 0) revert ZeroAmount();
        address owner;
        uint8 status;
        uint256 amount;
        bool inETH;
        if (p.open) {
            (owner,,,,, amount,, inETH,, status,,,) = positionManager.openPositionRequests(p.key);
            if (status != CANCELLED) revert NotPaid();
        } else {
            (owner,,,,,,, inETH,, status, amount,,) = positionManager.closePositionRequests(p.key);
            if (status != EXECUTED) revert NotPaid();
        }
        if (owner != account) revert NotTheAccounts();
        if (amount == 0) revert ZeroAmount();
        // The amount is of the dollar token only when the request's path is that token alone.
        address[] memory path = p.open
            ? positionManager.getOpenPositionRequestPath(p.key)
            : positionManager.getClosePositionRequestPath(p.key);
        if (inETH || path.length != 1 || path[0] != token) revert NotTheToken();
        // The sale is of what Callput paid: the account still holds it over the dollar token the bot bought
        // and has not spent (its credit with the guard, which calls this).
        if (ICallputTokenDecimals(token).balanceOf(account) < _creditOf(account) + amount) revert PayoutNotHeld();
        uint256 minEthOut = homeFloor(amount);
        if (p.minEthOut > minEthOut) minEthOut = p.minEthOut;

        (Call[] memory sale,) = swapper.plan(
            account,
            abi.encode(
                UniswapAdapter.Params({
                    v4: false,
                    buy: false,
                    token: token,
                    fee: swapFee,
                    tickSpacing: 0,
                    hooks: address(0),
                    via: address(0),
                    viaFee: 0,
                    viaTickSpacing: 0,
                    viaHooks: address(0),
                    amountIn: amount,
                    minOut: minEthOut
                })
            )
        );
        calls = new Call[](sale.length + 1);
        calls[0] = Call(address(claims), 0, abi.encodeCall(CallputClaims.mark, (claimId(p.key, p.open))));
        for (uint256 i = 0; i < sale.length; i++) {
            calls[i + 1] = sale[i];
        }
    }
}
