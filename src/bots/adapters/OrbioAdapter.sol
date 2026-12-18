// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IVenueAdapter} from "../IVenueAdapter.sol";
import {UniswapAdapter} from "./UniswapAdapter.sol";
import {Withdrawable} from "../../utils/Withdrawable.sol";
import {RootHolder, IRootHolderRegistry} from "../../utils/RootHolder.sol";

interface IOrbioExchange {
    function buyAndActivate(uint256 usdgIn, uint256 minCreditOut, bytes32 beneficiary, uint256 maxFills) external;
    function MAX_FILLS() external view returns (uint256);
}

interface IOrbioSpinnerAccount {
    function token() external view returns (uint256 chainId, address tokenContract, uint256 tokenId);
}

interface IOrbioV3Factory {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address);
}

interface IOrbioRouter {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

interface IOrbioToken {
    function approve(address spender, uint256 amount) external returns (bool);
}

/**
 * @title OrbioAdapter
 * @notice A top-up of the ORBIO balance of a Spinner's holder, paid with the ETH of the Spinner's
 * account: the ETH is swapped to USDG in the Uniswap V3 pool of wrapped ETH and USDG at `usdgFee`,
 * and the USDG buys CREDIT on ORBIO's exchange, which activates it to the holder
 * (`buyAndActivate`).
 *
 * params = abi.encode(Params)
 *
 * - At most `amountIn` of ETH goes to the Universal Router as value. It wraps it, swaps it for
 *   exactly `usdgIn` of USDG to the account, and unwraps the wrapped ETH the swap did not use back
 *   to the account as ETH.
 * - `usdgIn` of USDG is approved to the exchange and spent by `buyAndActivate` for at least
 *   `minCreditOut` CREDIT, over at most `maxFills` asks. The approval is reset to zero in the same
 *   plan. USDG the asks did not take stays in the account.
 * - The beneficiary is the Spinner's root holder, found as the guard finds it (`RootHolder`): the
 *   owner of the Spinner or, while that owner is a token-bound account, the owner of that account's
 *   token. It must be an address with no code, or an EIP-7702 delegation. No address comes from the
 *   params.
 *
 * The route's token is zero: the trade brings in no token that the guard counts.
 *
 * The admin can withdraw any ETH or ERC-20 tokens sent to this contract, to the treasury it sets
 * (`setTreasury`) only.
 */
contract OrbioAdapter is IVenueAdapter, Withdrawable {
    struct Params {
        uint256 amountIn;
        uint256 usdgIn;
        uint256 minCreditOut;
        uint256 maxFills;
    }

    /// The UniswapAdapter's Universal Router and wrapped ETH.
    address public immutable router;
    address public immutable weth;
    IOrbioExchange public immutable exchange;
    /// The token the exchange is paid in.
    address public immutable usdg;
    /// The fee of the Uniswap V3 pool of wrapped ETH and USDG the swap goes through.
    uint24 public immutable usdgFee;
    /// The collection whose holders receive the balance, and the token-bound accounts of its tokens.
    address public immutable collection;
    IRootHolderRegistry public immutable registry;
    address public immutable accountImplementation;

    /// Universal Router commands.
    uint8 private constant V3_SWAP_EXACT_OUT = 0x01;
    uint8 private constant WRAP_ETH = 0x0b;
    uint8 private constant UNWRAP_WETH = 0x0c;
    /// The router itself, as a recipient.
    address private constant ADDRESS_THIS = address(2);

    address public admin;
    /// Where withdrawals go (the admin sets it; none until then).
    address payable public treasury;

    error NotAdmin();
    error NoTreasury();
    error NoPool();
    error ZeroAmount();
    error BadFills();
    error NotSpinner();
    error NoHolder();
    error HolderIsContract();

    event AdminSet(address admin);
    event TreasurySet(address treasury);

    constructor(
        UniswapAdapter uniswap_,
        IOrbioExchange exchange_,
        address usdg_,
        uint24 usdgFee_,
        IOrbioV3Factory v3Factory_,
        address collection_,
        IRootHolderRegistry registry_,
        address accountImplementation_,
        address admin_
    ) {
        router = uniswap_.router();
        weth = uniswap_.weth();
        if (v3Factory_.getPool(weth, usdg_, usdgFee_) == address(0)) revert NoPool();
        exchange = exchange_;
        usdg = usdg_;
        usdgFee = usdgFee_;
        collection = collection_;
        registry = registry_;
        accountImplementation = accountImplementation_;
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

    /// @notice The address whose ORBIO balance a top-up from `account` credits: its Spinner's root holder.
    function beneficiaryOf(address account) public view returns (address holder) {
        if (account.code.length == 0) revert NotSpinner();
        (uint256 chainId, address tokenContract, uint256 tokenId) = IOrbioSpinnerAccount(account).token();
        if (chainId != block.chainid || tokenContract != collection) revert NotSpinner();
        if (registry.account(accountImplementation, bytes32(0), chainId, tokenContract, tokenId) != account) {
            revert NotSpinner();
        }
        holder = RootHolder.find(registry, accountImplementation, tokenContract, tokenId);
        if (holder == address(0)) revert NoHolder();
        if (holder.code.length != 0 && !_delegated(holder)) revert HolderIsContract();
    }

    /// Whether `who`'s code is an EIP-7702 delegation (0xef0100 and an address): a wallet with a key.
    function _delegated(address who) private view returns (bool) {
        if (who.code.length != 23) return false;
        bytes memory code = new bytes(3);
        assembly ("memory-safe") {
            extcodecopy(who, add(code, 32), 0, 3)
        }
        return code[0] == 0xef && code[1] == 0x01 && code[2] == 0x00;
    }

    function plan(address account, bytes calldata params)
        external
        view
        returns (Call[] memory calls, Route memory route)
    {
        Params memory p = abi.decode(params, (Params));
        if (p.amountIn == 0 || p.usdgIn == 0 || p.minCreditOut == 0) revert ZeroAmount();
        if (p.maxFills == 0 || p.maxFills > exchange.MAX_FILLS()) revert BadFills();
        bytes32 beneficiary = bytes32(uint256(uint160(beneficiaryOf(account))));

        bytes[] memory inputs = new bytes[](3);
        inputs[0] = abi.encode(ADDRESS_THIS, p.amountIn);
        // An exact-output path runs from the output: USDG, the fee, wrapped ETH.
        inputs[1] =
            abi.encode(account, p.usdgIn, p.amountIn, abi.encodePacked(usdg, usdgFee, weth), false, new uint256[](0));
        inputs[2] = abi.encode(account, uint256(0));

        calls = new Call[](4);
        calls[0] = Call(
            router,
            p.amountIn,
            abi.encodeCall(
                IOrbioRouter.execute,
                (abi.encodePacked(WRAP_ETH, V3_SWAP_EXACT_OUT, UNWRAP_WETH), inputs, block.timestamp)
            )
        );
        calls[1] = Call(usdg, 0, abi.encodeCall(IOrbioToken.approve, (address(exchange), p.usdgIn)));
        calls[2] = Call(
            address(exchange),
            0,
            abi.encodeCall(IOrbioExchange.buyAndActivate, (p.usdgIn, p.minCreditOut, beneficiary, p.maxFills))
        );
        calls[3] = Call(usdg, 0, abi.encodeCall(IOrbioToken.approve, (address(exchange), 0)));
        route = Route(address(0), bytes32(0), false);
    }
}
