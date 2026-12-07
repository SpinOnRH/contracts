// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IVenueAdapter} from "../IVenueAdapter.sol";
import {AdminWithdrawable} from "../../utils/Withdrawable.sol";
import {IERC6551AccountToken} from "../../perps/SpinPerpsInbox.sol";

interface IAtlasAdapterWeth {
    function withdraw(uint256 amount) external;
    function balanceOf(address) external view returns (uint256);
}

interface IAtlasAdapterSpokePool {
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

/**
 * @title AtlasAdapter
 * @notice Sends a Spinner's ETH from its token-bound account to its SpinAtlasAccount on Arbitrum,
 * through Across, as native ETH; and unwraps what comes back.
 *
 * params = abi.encode(Params)
 *
 * Out (`home` false): the recipient is the Spinner's own account on Arbitrum (its address follows from the token id,
 * the factory and the implementation there), the destination is Arbitrum and its WETH (native ETH
 * arrives); none can be chosen. `amount` is at least `minTransfer`. `outputAmount` is what arrives:
 * at most `amount`, and at least `amount` less the largest relay fee (`relayFeeBps` of the amount,
 * plus `relayFeeFlat`). `fillDeadline` is at least `MIN_FILL_PERIOD` from now. The other fields are
 * Across's (`depositV3`). An unfilled deposit is refunded
 * to the token-bound account, in WETH. The ETH leaves the token-bound account: the guard counts it
 * against the owner's limits and takes its fee on it. No token moves, so the route is none.
 *
 * Home (`home` true): Across pays a contract in WETH, so what the Spinner's account on Arbitrum sends
 * home, and a refund, arrive in the token-bound account as WETH. The account unwraps `amount` of its
 * WETH to ETH (all it holds, when that is less); with less than `minUnwrap`, the call reverts. The
 * other fields are unused. The ETH comes in, as a
 * sale's does, and the guard takes its fee on it. The route is WETH's, open: the WETH is the account's
 * own, and it only becomes the account's ETH.
 *
 * The admin sets the bounds, and can withdraw any ETH or ERC-20 tokens sent to this contract, to the
 * treasury it sets only.
 */
contract AtlasAdapter is IVenueAdapter, AdminWithdrawable {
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
    /// WETH on this chain: Across's input token for native ETH.
    address public immutable weth;
    /// Arbitrum, its WETH, and the SpinAtlasFactory there with the contract its accounts are proxies of.
    uint256 public immutable accountChainId;
    address public immutable accountWeth;
    address public immutable atlasFactory;
    address public immutable atlasImplementation;
    /// The Spinner collection the accounts on Arbitrum were made for: only its accounts trade here.
    address public immutable collection;

    /// The least time Across has to fill a transfer.
    uint32 public constant MIN_FILL_PERIOD = 10 minutes;

    /// The most a transfer gives up to its relayer: `relayFeeBps` of the amount, plus `relayFeeFlat` (wei).
    uint16 public relayFeeBps = 30;
    uint64 public relayFeeFlat = 0.00003 ether;
    /// The least one transfer sends.
    uint64 public minTransfer = 0.004 ether;
    /// The least WETH a `home` unwraps: above what a trade's gas refund can cost the account.
    uint64 public minUnwrap = 0.0015 ether;

    event RelayFeeSet(uint16 relayFeeBps, uint64 relayFeeFlat, uint64 minTransfer);
    event MinUnwrapSet(uint64 minUnwrap);

    error RelayFeeTooHigh();
    error RelayFeeOverAll();
    error OutputOverInput();
    error UnderMinimum();
    error NothingToUnwrap();
    error FillTooSoon();
    error NotThisCollection();

    constructor(
        address spokePool_,
        address weth_,
        uint256 accountChainId_,
        address accountWeth_,
        address atlasFactory_,
        address atlasImplementation_,
        address collection_
    ) {
        collection = collection_;
        spokePool = spokePool_;
        weth = weth_;
        accountChainId = accountChainId_;
        accountWeth = accountWeth_;
        atlasFactory = atlasFactory_;
        atlasImplementation = atlasImplementation_;
        emit RelayFeeSet(relayFeeBps, relayFeeFlat, minTransfer);
        emit MinUnwrapSet(minUnwrap);
    }

    function setRelayFee(uint16 relayFeeBps_, uint64 relayFeeFlat_, uint64 minTransfer_) external {
        if (msg.sender != admin) revert NotAdmin();
        if (relayFeeBps_ > 10_000) revert RelayFeeOverAll();
        relayFeeBps = relayFeeBps_;
        relayFeeFlat = relayFeeFlat_;
        minTransfer = minTransfer_;
        emit RelayFeeSet(relayFeeBps_, relayFeeFlat_, minTransfer_);
    }

    function setMinUnwrap(uint64 minUnwrap_) external {
        if (msg.sender != admin) revert NotAdmin();
        minUnwrap = minUnwrap_;
        emit MinUnwrapSet(minUnwrap_);
    }

    /// @notice The address of Spinner `tokenId`'s SpinAtlasAccount on Arbitrum.
    function atlasAccountOf(uint256 tokenId) public view returns (address) {
        return Clones.predictDeterministicAddress(atlasImplementation, bytes32(tokenId), atlasFactory);
    }

    function plan(address account, bytes calldata params)
        external
        view
        returns (Call[] memory calls, Route memory route_)
    {
        Params memory p = abi.decode(params, (Params));
        (, address tokenContract, uint256 tokenId) = IERC6551AccountToken(account).token();
        if (tokenContract != collection) revert NotThisCollection();
        if (p.home) {
            // `amount` of the account's WETH, or all it holds when that is less.
            uint256 wrapped = IAtlasAdapterWeth(weth).balanceOf(account);
            if (p.amount < wrapped) wrapped = p.amount;
            if (wrapped == 0 || wrapped < minUnwrap) revert NothingToUnwrap();
            calls = new Call[](1);
            calls[0] = Call(weth, 0, abi.encodeCall(IAtlasAdapterWeth.withdraw, (wrapped)));
            return (calls, Route(weth, bytes32(0), true));
        }
        if (p.amount < minTransfer) revert UnderMinimum();
        if (p.outputAmount > p.amount) revert OutputOverInput();
        uint256 fee = (p.amount * relayFeeBps) / 10_000 + relayFeeFlat;
        if (fee > p.amount || p.outputAmount < p.amount - fee) revert RelayFeeTooHigh();
        if (p.fillDeadline < block.timestamp + MIN_FILL_PERIOD) revert FillTooSoon();
        calls = new Call[](1);
        calls[0] = Call(
            spokePool,
            p.amount,
            abi.encodeCall(
                IAtlasAdapterSpokePool.depositV3,
                (
                    account,
                    atlasAccountOf(tokenId),
                    weth,
                    accountWeth,
                    p.amount,
                    p.outputAmount,
                    accountChainId,
                    p.exclusiveRelayer,
                    p.quoteTimestamp,
                    p.fillDeadline,
                    p.exclusivityParameter,
                    ""
                )
            )
        );
        route_ = Route(address(0), bytes32(0), false);
    }
}
