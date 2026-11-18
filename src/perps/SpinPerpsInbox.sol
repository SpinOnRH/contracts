// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Withdrawable} from "../utils/Withdrawable.sol";

interface IERC6551AccountToken {
    function token() external view returns (uint256 chainId, address tokenContract, uint256 tokenId);
}

interface IERC6551RegistryAccount {
    function account(address implementation, bytes32 salt, uint256 chainId, address tokenContract, uint256 tokenId)
        external
        view
        returns (address);
}

/**
 * @title SpinPerpsInbox
 * @notice Receives the dollar token that Spinners' perps accounts send home through Across, and
 * holds each amount for the Spinner whose token id came with it, until that Spinner's token-bound
 * account claims it. The collection is fixed: Spinners of another collection have another inbox.
 *
 * The admin can withdraw ETH and other tokens sent to this contract, and the dollar token above
 * what Spinners are owed, to the treasury it sets only.
 */
contract SpinPerpsInbox is Withdrawable {
    using SafeERC20 for IERC20;

    /// Across's SpokePool on this chain: the only caller of `handleV3AcrossMessage`.
    address public immutable spokePool;
    IERC20 public immutable token;
    IERC6551RegistryAccount public immutable registry;
    /// The ERC-6551 implementation Spinner accounts are created with (salt 0).
    address public immutable accountImplementation;
    address public immutable collection;

    address public admin;
    address payable public treasury;
    /// Token id => the amount its account can claim.
    mapping(uint256 => uint256) public owed;
    uint256 public totalOwed;

    event Received(uint256 indexed tokenId, uint256 amount);
    event Claimed(uint256 indexed tokenId, address indexed account, uint256 amount);
    event AdminSet(address admin);
    event TreasurySet(address treasury);

    error NotSpokePool();
    error WrongToken();
    error NotSpinnerAccount();
    error NotAdmin();
    error NoTreasury();
    error OwedToSpinners();

    constructor(
        address spokePool_,
        IERC20 token_,
        IERC6551RegistryAccount registry_,
        address accountImplementation_,
        address collection_
    ) {
        spokePool = spokePool_;
        token = token_;
        registry = registry_;
        accountImplementation = accountImplementation_;
        collection = collection_;
        admin = msg.sender;
        emit AdminSet(msg.sender);
    }

    /// @notice Across calls this after it sends `amount` of `tokenSent` here. `message` is the token id
    /// (one uint256) of the Spinner the amount is for.
    function handleV3AcrossMessage(address tokenSent, uint256 amount, address, bytes calldata message) external {
        if (msg.sender != spokePool) revert NotSpokePool();
        if (tokenSent != address(token)) revert WrongToken();
        if (amount == 0) return;
        uint256 tokenId = abi.decode(message, (uint256));
        owed[tokenId] += amount;
        totalOwed += amount;
        emit Received(tokenId, amount);
    }

    /// @notice Sends the calling Spinner account everything it is owed. Only a Spinner's own
    /// token-bound account can call it.
    function claim() external returns (uint256 amount) {
        (uint256 chainId, address tokenContract, uint256 tokenId) = IERC6551AccountToken(msg.sender).token();
        if (chainId != block.chainid || tokenContract != collection || accountOf(tokenId) != msg.sender) {
            revert NotSpinnerAccount();
        }
        amount = owed[tokenId];
        owed[tokenId] = 0;
        totalOwed -= amount;
        token.safeTransfer(msg.sender, amount);
        emit Claimed(tokenId, msg.sender, amount);
    }

    /// @notice The token-bound account of Spinner `tokenId`.
    function accountOf(uint256 tokenId) public view returns (address) {
        return registry.account(accountImplementation, bytes32(0), block.chainid, collection, tokenId);
    }

    /// @notice Sends the dollar token this contract holds above what Spinners are owed to the treasury.
    function withdrawExcess() external returns (uint256 amount) {
        if (msg.sender != admin) revert NotAdmin();
        amount = token.balanceOf(address(this)) - totalOwed;
        token.safeTransfer(_withdrawTo(), amount);
        emit BalanceWithdrawn(address(token), _withdrawTo(), amount);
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

    function _authorizeWithdraw(address token_) internal view override {
        if (msg.sender != admin) revert NotAdmin();
        if (token_ == address(token)) revert OwedToSpinners();
    }

    function _withdrawTo() internal view override returns (address payable) {
        if (treasury == address(0)) revert NoTreasury();
        return treasury;
    }
}
