// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AdminWithdrawable} from "../../utils/Withdrawable.sol";

/**
 * @title CallputClaims
 * @notice A record of the ids an account has marked. `mark` succeeds once for an account and an
 * id, and reverts after that. CallputAdapter marks the id of a Callput request as the first call
 * of the trade that sells what the request paid, so the trade cannot be made twice.
 *
 * The contract holds no funds in its operation. The admin can withdraw any ETH or ERC-20 tokens
 * sent to it, to the treasury it sets only.
 */
contract CallputClaims is AdminWithdrawable {
    /// account => id => marked.
    mapping(address => mapping(bytes32 => bool)) public marked;

    event Marked(address indexed account, bytes32 indexed id);

    error AlreadyMarked();

    /// @notice Marks `id` for the caller. Reverts if the caller marked it before.
    function mark(bytes32 id) external {
        if (marked[msg.sender][id]) revert AlreadyMarked();
        marked[msg.sender][id] = true;
        emit Marked(msg.sender, id);
    }
}
