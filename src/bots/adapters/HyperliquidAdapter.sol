// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IVenueAdapter} from "../IVenueAdapter.sol";
import {AdminWithdrawable} from "../../utils/Withdrawable.sol";
import {ISpokePool} from "../../perps/SpinPerpsAccount.sol";
import {SpinPerpsInbox, IERC6551AccountToken} from "../../perps/SpinPerpsInbox.sol";

interface IERC20Approval {
    function approve(address spender, uint256 amount) external returns (bool);
}

/**
 * @title HyperliquidAdapter
 * @notice Moves a Spinner's dollar token between its token-bound account and its perps account
 * on HyperEVM (SpinPerpsAccount), through Across.
 *
 * params = abi.encode(Params)
 *
 * Out (`home` false): the account approves `amount` to Across's SpokePool, deposits it, and
 * sets the approval to zero. The recipient is the Spinner's own perps account (its address
 * follows from the token id), the destination is the perps chain and its USDC; none can be
 * chosen. `amount` is at least `minTransfer`. `outputAmount` is what arrives: at most `amount`,
 * and at least `amount` less the largest relay fee (`relayFeeBps` of the amount, plus
 * `relayFeeFlat`). The other fields are Across's (`depositV3`). An unfilled deposit is refunded
 * to the account, with no credit on a route: its holder moves it.
 *
 * Home (`home` true): the account claims what SpinPerpsInbox holds for it. A claim of nothing
 * reverts. The other fields are unused.
 *
 * `route` is the one route (see `Routes`) whose credit the guard takes the dollar token from,
 * and gives it to: the route the bot buys and sells the dollar token through.
 *
 * The admin sets the route and the bounds, and can withdraw any ETH or ERC-20 tokens sent to this
 * contract, to the treasury it sets only.
 */
contract HyperliquidAdapter is IVenueAdapter, AdminWithdrawable {
    struct Params {
        bool home;
        uint256 amount;
        uint256 outputAmount;
        address exclusiveRelayer;
        uint32 quoteTimestamp;
        uint32 fillDeadline;
        uint32 exclusivityParameter;
    }

    address public immutable spokePool;
    /// The dollar token on this chain.
    address public immutable token;
    SpinPerpsInbox public immutable inbox;
    /// The perps chain, its USDC, and the SpinPerpsFactory there with the contract its accounts are proxies of.
    uint256 public immutable perpsChainId;
    address public immutable perpsToken;
    address public immutable perpsFactory;
    address public immutable perpsImplementation;
    /// The Spinner collection the perps accounts were made for: only its accounts trade here.
    address public immutable collection;

    /// The route of the dollar token's credit.
    bytes32 public route;
    /// The most a transfer gives up to its relayer: `relayFeeBps` of the amount, plus `relayFeeFlat`.
    uint16 public relayFeeBps = 100;
    uint64 public relayFeeFlat = 100_000;
    /// The least one transfer sends.
    uint64 public minTransfer = 5_000_000;

    event RouteSet(bytes32 route);
    event RelayFeeSet(uint16 relayFeeBps, uint64 relayFeeFlat, uint64 minTransfer);

    error RelayFeeTooHigh();
    error RelayFeeOverAll();
    error OutputOverInput();
    error UnderMinimum();
    error NothingOwed();
    error NotThisCollection();

    constructor(
        address spokePool_,
        address token_,
        SpinPerpsInbox inbox_,
        uint256 perpsChainId_,
        address perpsToken_,
        address perpsFactory_,
        address perpsImplementation_,
        bytes32 route_,
        address collection_
    ) {
        collection = collection_;
        spokePool = spokePool_;
        token = token_;
        inbox = inbox_;
        perpsChainId = perpsChainId_;
        perpsToken = perpsToken_;
        perpsFactory = perpsFactory_;
        perpsImplementation = perpsImplementation_;
        route = route_;
        emit RouteSet(route_);
    }

    function setRoute(bytes32 route_) external {
        if (msg.sender != admin) revert NotAdmin();
        route = route_;
        emit RouteSet(route_);
    }

    function setRelayFee(uint16 relayFeeBps_, uint64 relayFeeFlat_, uint64 minTransfer_) external {
        if (msg.sender != admin) revert NotAdmin();
        if (relayFeeBps_ > 10_000) revert RelayFeeOverAll();
        relayFeeBps = relayFeeBps_;
        relayFeeFlat = relayFeeFlat_;
        minTransfer = minTransfer_;
        emit RelayFeeSet(relayFeeBps_, relayFeeFlat_, minTransfer_);
    }

    /// @notice The address of Spinner `tokenId`'s perps account on the perps chain.
    function perpsAccountOf(uint256 tokenId) public view returns (address) {
        return Clones.predictDeterministicAddress(perpsImplementation, bytes32(tokenId), perpsFactory);
    }

    function plan(address account, bytes calldata params)
        external
        view
        returns (Call[] memory calls, Route memory route_)
    {
        Params memory p = abi.decode(params, (Params));
        route_ = Route(token, route, false);
        (, address tokenContract, uint256 tokenId) = IERC6551AccountToken(account).token();
        if (tokenContract != collection) revert NotThisCollection();
        if (p.home) {
            if (inbox.owed(tokenId) == 0) revert NothingOwed();
            calls = new Call[](1);
            calls[0] = Call(address(inbox), 0, abi.encodeCall(SpinPerpsInbox.claim, ()));
            return (calls, route_);
        }
        if (p.amount < minTransfer) revert UnderMinimum();
        if (p.outputAmount > p.amount) revert OutputOverInput();
        uint256 fee = (p.amount * relayFeeBps) / 10_000 + relayFeeFlat;
        if (fee > p.amount || p.outputAmount < p.amount - fee) revert RelayFeeTooHigh();
        calls = new Call[](3);
        calls[0] = Call(token, 0, abi.encodeCall(IERC20Approval.approve, (spokePool, p.amount)));
        calls[1] = Call(
            spokePool,
            0,
            abi.encodeCall(
                ISpokePool.depositV3,
                (
                    account,
                    perpsAccountOf(tokenId),
                    token,
                    perpsToken,
                    p.amount,
                    p.outputAmount,
                    perpsChainId,
                    p.exclusiveRelayer,
                    p.quoteTimestamp,
                    p.fillDeadline,
                    p.exclusivityParameter,
                    ""
                )
            )
        );
        calls[2] = Call(token, 0, abi.encodeCall(IERC20Approval.approve, (spokePool, 0)));
    }
}
