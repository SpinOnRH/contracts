// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// A venue adapter may say that a trade closes a holding and what ETH the venue itself asks for that.
interface IVenueExit {
    /// @return The most ETH the trade `params` sends for `account` as the venue's own charge for a close;
    /// zero when the trade is not a close.
    function exitCost(address account, bytes calldata params) external view returns (uint256);
}
