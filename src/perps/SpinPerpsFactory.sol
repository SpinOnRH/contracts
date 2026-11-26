// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {AdminWithdrawable} from "../utils/Withdrawable.sol";
import {SpinPerpsAccount} from "./SpinPerpsAccount.sol";

/**
 * @title SpinPerpsFactory
 * @notice Creates each Spinner's SpinPerpsAccount on HyperEVM, at an address fixed by the token id,
 * and holds what every account reads: the operators, the builder whose fee the accounts approve,
 * the bounds of a transfer home, the gas fee, and the time of the last ping.
 *
 * Operators and the admin ping it. Once it has had no ping for an account's `IDLE_PERIOD`, anyone
 * can bring an account's USDC home (`SpinPerpsAccount.fromCore`, `sendHomeWhenIdle`).
 *
 * Every account belongs to one collection: the one of the inbox that the accounts send home to.
 *
 * The admin sets the operators, the builder, the bounds of a transfer home and the gas fee, and can withdraw any ETH or ERC-20 tokens sent to
 * this contract, to the treasury it sets only.
 */
contract SpinPerpsFactory is AdminWithdrawable {
    /// The SpinPerpsAccount every account is a minimal proxy of.
    address public immutable implementation;

    mapping(address => bool) public isOperator;
    /// The builder each account approves in `setUp`, and its fee in tenths of a basis point. None while zero.
    address public builder;
    uint64 public builderFeeRate;
    /// The most an account's transfer home gives up to its relayer: `relayFeeBps` of the amount, plus `relayFeeFlat`.
    uint16 public relayFeeBps = 100;
    uint64 public relayFeeFlat = 100_000;
    /// The least an account sends home in one transfer.
    uint64 public minTransfer = 5_000_000;
    /// What an account's `sendHome` pays the calling operator, in USDC, for the gas of the account's calls.
    uint64 public gasFee = 10_000;
    /// When an operator or the admin last pinged.
    uint64 public lastPingAt;

    event AccountCreated(uint256 indexed tokenId, address account);
    event OperatorSet(address indexed operator, bool enabled);
    event BuilderSet(address builder, uint64 builderFeeRate);
    event RelayFeeSet(uint16 relayFeeBps, uint64 relayFeeFlat, uint64 minTransfer);
    event GasFeeSet(uint64 gasFee);
    event Pinged(address indexed by);

    error RelayFeeOverAll();
    error NotOperator();

    constructor(address implementation_) {
        implementation = implementation_;
        lastPingAt = uint64(block.timestamp);
    }

    /// @notice Says the operators are at work: the accounts stay closed to everyone else for another idle period.
    function ping() external {
        if (!isOperator[msg.sender] && msg.sender != admin) revert NotOperator();
        lastPingAt = uint64(block.timestamp);
        emit Pinged(msg.sender);
    }

    /// @notice The address of `tokenId`'s account, created or not.
    function accountOf(uint256 tokenId) public view returns (address) {
        return Clones.predictDeterministicAddress(implementation, bytes32(tokenId));
    }

    /// @notice Creates `tokenId`'s account if it does not exist yet. Anyone can call it.
    function create(uint256 tokenId) external returns (address account) {
        account = accountOf(tokenId);
        if (account.code.length > 0) return account;
        Clones.cloneDeterministic(implementation, bytes32(tokenId));
        SpinPerpsAccount(account).initialize(tokenId);
        emit AccountCreated(tokenId, account);
    }

    function setOperator(address operator, bool enabled) external {
        if (msg.sender != admin) revert NotAdmin();
        isOperator[operator] = enabled;
        emit OperatorSet(operator, enabled);
    }

    function setBuilder(address builder_, uint64 builderFeeRate_) external {
        if (msg.sender != admin) revert NotAdmin();
        builder = builder_;
        builderFeeRate = builderFeeRate_;
        emit BuilderSet(builder_, builderFeeRate_);
    }

    function setGasFee(uint64 gasFee_) external {
        if (msg.sender != admin) revert NotAdmin();
        gasFee = gasFee_;
        emit GasFeeSet(gasFee_);
    }

    function setRelayFee(uint16 relayFeeBps_, uint64 relayFeeFlat_, uint64 minTransfer_) external {
        if (msg.sender != admin) revert NotAdmin();
        if (relayFeeBps_ > 10_000) revert RelayFeeOverAll();
        relayFeeBps = relayFeeBps_;
        relayFeeFlat = relayFeeFlat_;
        minTransfer = minTransfer_;
        emit RelayFeeSet(relayFeeBps_, relayFeeFlat_, minTransfer_);
    }
}
