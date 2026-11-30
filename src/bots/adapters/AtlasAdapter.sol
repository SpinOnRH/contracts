// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IVenueAdapter} from "../IVenueAdapter.sol";
import {AdminWithdrawable} from "../../utils/Withdrawable.sol";
import {IERC6551AccountToken} from "../../perps/SpinPerpsInbox.sol";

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
 * through Across, as native ETH.
 *
 * params = abi.encode(Params)
 *
 * The recipient is the Spinner's own account on Arbitrum (its address follows from the token id,
 * the factory and the implementation there), the destination is Arbitrum and its WETH (native ETH
 * arrives); none can be chosen. `amount` is at least `minTransfer`. `outputAmount` is what arrives:
 * at most `amount`, and at least `amount` less the largest relay fee (`relayFeeBps` of the amount,
 * plus `relayFeeFlat`). The other fields are Across's (`depositV3`). An unfilled deposit is refunded
 * to the token-bound account.
 *
 * The ETH leaves the token-bound account: the guard counts it against the owner's limits and takes
 * its fee on it. No token moves, so the route is none.
 *
 * The admin sets the bounds, and can withdraw any ETH or ERC-20 tokens sent to this contract, to the
 * treasury it sets only.
 */
contract AtlasAdapter is IVenueAdapter, AdminWithdrawable {
    struct Params {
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
    uint256 public immutable atlasChainId;
    address public immutable atlasWeth;
    address public immutable atlasFactory;
    address public immutable atlasImplementation;

    /// The most a transfer gives up to its relayer: `relayFeeBps` of the amount, plus `relayFeeFlat` (wei).
    uint16 public relayFeeBps = 100;
    uint64 public relayFeeFlat = 0.0001 ether;
    /// The least one transfer sends.
    uint64 public minTransfer = 0.002 ether;

    event RelayFeeSet(uint16 relayFeeBps, uint64 relayFeeFlat, uint64 minTransfer);

    error RelayFeeTooHigh();
    error RelayFeeOverAll();
    error OutputOverInput();
    error UnderMinimum();

    constructor(
        address spokePool_,
        address weth_,
        uint256 atlasChainId_,
        address atlasWeth_,
        address atlasFactory_,
        address atlasImplementation_
    ) {
        spokePool = spokePool_;
        weth = weth_;
        atlasChainId = atlasChainId_;
        atlasWeth = atlasWeth_;
        atlasFactory = atlasFactory_;
        atlasImplementation = atlasImplementation_;
    }

    function setRelayFee(uint16 relayFeeBps_, uint64 relayFeeFlat_, uint64 minTransfer_) external {
        if (msg.sender != admin) revert NotAdmin();
        if (relayFeeBps_ > 10_000) revert RelayFeeOverAll();
        relayFeeBps = relayFeeBps_;
        relayFeeFlat = relayFeeFlat_;
        minTransfer = minTransfer_;
        emit RelayFeeSet(relayFeeBps_, relayFeeFlat_, minTransfer_);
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
        (,, uint256 tokenId) = IERC6551AccountToken(account).token();
        if (p.amount < minTransfer) revert UnderMinimum();
        if (p.outputAmount > p.amount) revert OutputOverInput();
        uint256 fee = (p.amount * relayFeeBps) / 10_000 + relayFeeFlat;
        if (fee > p.amount || p.outputAmount < p.amount - fee) revert RelayFeeTooHigh();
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
                    atlasWeth,
                    p.amount,
                    p.outputAmount,
                    atlasChainId,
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
