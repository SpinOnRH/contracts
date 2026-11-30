// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {AdminWithdrawable} from "../utils/Withdrawable.sol";
import {SpinAtlasAccount} from "./SpinAtlasAccount.sol";

/**
 * @title SpinAtlasFactory
 * @notice Creates each Spinner's SpinAtlasAccount on Arbitrum, at an address fixed by the token id,
 * and holds what every account reads: the operators, each Spinner's ATLAS address, where and how a
 * deposit reaches ATLAS, the Uniswap pool fee of its swaps and how far a swap may be from
 * Chainlink's price, the bounds of a transfer home, the gas fee, and the time of the last ping.
 *
 * A Spinner's ATLAS address is set once, and cannot be changed. Anyone can set it with the
 * registrar's signature over `atlasAddressMessage`: the registrar is the key that knows every
 * Spinner's ATLAS address, and no operator holds it.
 *
 * Operators call the accounts through it (`deposit`, `sendHome`): it creates an account and sets its
 * ATLAS address when a deposit needs it, measures the gas of the whole call, and the account pays
 * it back to the operator: at most `maxGasPrice` a unit of gas, plus the parent chain's fee of the
 * transaction, which is paid back once in a transaction whatever its number of calls; at most
 * `maxGasRefund` a call.
 *
 * An operator's call is also a ping, as `ping` is. Once it has had no ping for an account's
 * `IDLE_PERIOD`, anyone can send that account's funds home (`SpinAtlasAccount.sendHomeWhenIdle`).
 *
 * The admin sets the operators and the settings, and can withdraw any ETH or ERC-20 tokens sent to
 * this contract, to the treasury it sets only.
 */
contract SpinAtlasFactory is AdminWithdrawable {
    /// The SpinAtlasAccount every account is a minimal proxy of.
    address public immutable implementation;

    mapping(address => bool) public isOperator;
    /// Token id => the Spinner's ATLAS address (its wallet's Main account). Set once.
    mapping(uint256 => address) public atlasAddressOf;

    /// Where USDT0's transfer goes: ATLAS's LayerZero endpoint id, its deposit composer, the ATLAS
    /// chain id its message names, and the LayerZero options of the transfer.
    uint32 public atlasEid;
    bytes32 public atlasComposer;
    uint32 public atlasChainId;
    bytes public atlasOptions;
    /// The fee tier of the Uniswap pool of WETH and USDT0 the accounts swap in.
    uint24 public poolFee;
    /// The most a swap may give under Chainlink's ETH / USD price (USDT0 counted as one dollar), in basis
    /// points, and the oldest price a swap takes, in seconds.
    uint16 public maxSlippageBps = 50;
    uint32 public priceMaxAge = 3 hours;
    /// The key whose signature sets a Spinner's ATLAS address. None while zero: no address can be set.
    address public registrar;
    /// The most a transfer home gives up to its relayer: `relayFeeBps` of the amount, plus `relayFeeFlat` (wei).
    uint16 public relayFeeBps = 30;
    uint64 public relayFeeFlat = 0.00003 ether;
    /// The least ETH an account swaps to USDT0, and the least it sends home, in one call.
    uint64 public minTransfer = 0.004 ether;
    /// The most a unit of gas is paid back at, the most one call is paid back, and the gas of a call
    /// outside what is measured (the transaction's base cost, its calldata, the payment back).
    uint64 public maxGasPrice = 0.1 gwei;
    uint64 public maxGasRefund = 0.0002 ether;
    uint32 public gasOverhead = 60_000;
    /// When an operator or the admin last pinged.
    uint64 public lastPingAt;

    event AccountCreated(uint256 indexed tokenId, address account);
    event OperatorSet(address indexed operator, bool enabled);
    event AtlasAddressSet(uint256 indexed tokenId, address atlasAddress);
    event AtlasSet(uint32 eid, bytes32 composer, uint32 chainId, bytes options);
    event PoolFeeSet(uint24 poolFee);
    event SwapBoundsSet(uint16 maxSlippageBps, uint32 priceMaxAge);
    event RegistrarSet(address registrar);
    event RelayFeeSet(uint16 relayFeeBps, uint64 relayFeeFlat, uint64 minTransfer);
    event GasCapsSet(uint64 maxGasPrice, uint64 maxGasRefund, uint32 gasOverhead);
    event Pinged(address indexed by);

    error NotOperator();
    error ShareOverAll();
    error AtlasAddressIsSet();
    error ZeroAddress();
    error BadSignature();

    /// ArbGasInfo: the current transaction's parent-chain fee, on Arbitrum chains.
    address private constant ARB_GAS_INFO = 0x000000000000000000000000000000000000006C;
    /// The transient slot that says this transaction's parent-chain fee was paid back already.
    bytes32 private constant PARENT_FEE_PAID = keccak256("spin.atlas.parentFeePaid");

    constructor(
        address implementation_,
        uint32 atlasEid_,
        bytes32 atlasComposer_,
        uint32 atlasChainId_,
        bytes memory atlasOptions_,
        uint24 poolFee_
    ) {
        implementation = implementation_;
        atlasEid = atlasEid_;
        atlasComposer = atlasComposer_;
        atlasChainId = atlasChainId_;
        atlasOptions = atlasOptions_;
        poolFee = poolFee_;
        lastPingAt = uint64(block.timestamp);
        emit AtlasSet(atlasEid_, atlasComposer_, atlasChainId_, atlasOptions_);
        emit PoolFeeSet(poolFee_);
        emit SwapBoundsSet(maxSlippageBps, priceMaxAge);
        emit RelayFeeSet(relayFeeBps, relayFeeFlat, minTransfer);
        emit GasCapsSet(maxGasPrice, maxGasRefund, gasOverhead);
    }

    modifier onlyOperator() {
        if (!isOperator[msg.sender]) revert NotOperator();
        _;
    }

    modifier operatorOrAdmin() {
        if (!isOperator[msg.sender] && msg.sender != admin) revert NotOperator();
        _;
    }

    /// @notice Says the operators are at work: the accounts stay closed to everyone else for another idle period.
    function ping() external operatorOrAdmin {
        lastPingAt = uint64(block.timestamp);
        emit Pinged(msg.sender);
    }

    // ── Operator ────────────────────────────────────────────────────────

    /// @notice `tokenId`'s account deposits to ATLAS (`SpinAtlasAccount.deposit`), and pays back the
    /// gas of the whole call. Creates the account if it does not exist yet, and sets its ATLAS address
    /// with `registration` (abi.encode(atlasAddress, the registrar's signature)) if it is not set yet;
    /// an empty `registration` sets nothing.
    function deposit(uint256 tokenId, uint256 ethIn, uint256 minUsdt0, uint256 maxLzFee, bytes calldata registration)
        external
        onlyOperator
        returns (uint256 sent, uint256 lzFee)
    {
        uint256 gasAtStart = gasleft();
        SpinAtlasAccount account = SpinAtlasAccount(payable(create(tokenId)));
        if (registration.length > 0 && atlasAddressOf[tokenId] == address(0)) {
            (address atlasAddress, bytes memory signature) = abi.decode(registration, (address, bytes));
            _setAtlasAddress(tokenId, atlasAddress, signature);
        }
        (sent, lzFee) = account.deposit(ethIn, minUsdt0, maxLzFee);
        _operatorDone(account, gasAtStart);
    }

    /// @notice `tokenId`'s account sends ETH home (`SpinAtlasAccount.sendHome`), and pays back the gas
    /// of the whole call.
    function sendHome(
        uint256 tokenId,
        uint256 usdt0In,
        uint256 minEth,
        uint256 inputAmount,
        uint256 outputAmount,
        address exclusiveRelayer,
        uint32 quoteTimestamp,
        uint32 fillDeadline,
        uint32 exclusivityParameter
    ) external onlyOperator {
        uint256 gasAtStart = gasleft();
        SpinAtlasAccount account = SpinAtlasAccount(payable(create(tokenId)));
        account.sendHome(
            usdt0In,
            minEth,
            inputAmount,
            outputAmount,
            exclusiveRelayer,
            quoteTimestamp,
            fillDeadline,
            exclusivityParameter
        );
        _operatorDone(account, gasAtStart);
    }

    /// @notice What an operator's call of `gasUsed` gas is paid back, with `parentFee` of the parent
    /// chain's: at most `maxGasPrice` a unit, at most `maxGasRefund` in all.
    function gasRefund(uint256 gasUsed, uint256 parentFee) public view returns (uint256 refund) {
        uint256 price = tx.gasprice < maxGasPrice ? tx.gasprice : maxGasPrice;
        refund = (gasUsed + gasOverhead) * price + parentFee;
        if (refund > maxGasRefund) refund = maxGasRefund;
    }

    /// @notice The address of `tokenId`'s account, created or not.
    function accountOf(uint256 tokenId) public view returns (address) {
        return Clones.predictDeterministicAddress(implementation, bytes32(tokenId));
    }

    /// @notice Creates `tokenId`'s account if it does not exist yet. Anyone can call it.
    function create(uint256 tokenId) public returns (address account) {
        account = accountOf(tokenId);
        if (account.code.length > 0) return account;
        Clones.cloneDeterministic(implementation, bytes32(tokenId));
        SpinAtlasAccount(payable(account)).initialize(tokenId);
        emit AccountCreated(tokenId, account);
    }

    /// @notice What the registrar signs (EIP-191) to set `atlasAddress` as `tokenId`'s ATLAS address here.
    function atlasAddressMessage(uint256 tokenId, address atlasAddress) public view returns (bytes32) {
        return keccak256(abi.encode("spin.atlas.address", block.chainid, address(this), tokenId, atlasAddress));
    }

    /// @notice Sets `tokenId`'s ATLAS address, once, with the registrar's signature over
    /// `atlasAddressMessage`. Anyone can send it.
    function setAtlasAddress(uint256 tokenId, address atlasAddress, bytes calldata signature) external {
        _setAtlasAddress(tokenId, atlasAddress, signature);
    }

    function _setAtlasAddress(uint256 tokenId, address atlasAddress, bytes memory signature) internal {
        if (atlasAddress == address(0)) revert ZeroAddress();
        bytes32 digest = MessageHashUtils.toEthSignedMessageHash(atlasAddressMessage(tokenId, atlasAddress));
        (address signer, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, signature);
        if (err != ECDSA.RecoverError.NoError || signer == address(0) || signer != registrar) revert BadSignature();
        if (atlasAddressOf[tokenId] != address(0)) revert AtlasAddressIsSet();
        atlasAddressOf[tokenId] = atlasAddress;
        emit AtlasAddressSet(tokenId, atlasAddress);
    }

    function setOperator(address operator, bool enabled) external {
        if (msg.sender != admin) revert NotAdmin();
        isOperator[operator] = enabled;
        emit OperatorSet(operator, enabled);
    }

    function setAtlas(uint32 eid, bytes32 composer, uint32 chainId, bytes calldata options) external {
        if (msg.sender != admin) revert NotAdmin();
        atlasEid = eid;
        atlasComposer = composer;
        atlasChainId = chainId;
        atlasOptions = options;
        emit AtlasSet(eid, composer, chainId, options);
    }

    function setPoolFee(uint24 poolFee_) external {
        if (msg.sender != admin) revert NotAdmin();
        poolFee = poolFee_;
        emit PoolFeeSet(poolFee_);
    }

    function setSwapBounds(uint16 maxSlippageBps_, uint32 priceMaxAge_) external {
        if (msg.sender != admin) revert NotAdmin();
        if (maxSlippageBps_ > 10_000) revert ShareOverAll();
        maxSlippageBps = maxSlippageBps_;
        priceMaxAge = priceMaxAge_;
        emit SwapBoundsSet(maxSlippageBps_, priceMaxAge_);
    }

    function setRegistrar(address registrar_) external {
        if (msg.sender != admin) revert NotAdmin();
        registrar = registrar_;
        emit RegistrarSet(registrar_);
    }

    function setRelayFee(uint16 relayFeeBps_, uint64 relayFeeFlat_, uint64 minTransfer_) external {
        if (msg.sender != admin) revert NotAdmin();
        if (relayFeeBps_ > 10_000) revert ShareOverAll();
        relayFeeBps = relayFeeBps_;
        relayFeeFlat = relayFeeFlat_;
        minTransfer = minTransfer_;
        emit RelayFeeSet(relayFeeBps_, relayFeeFlat_, minTransfer_);
    }

    function setGasCaps(uint64 maxGasPrice_, uint64 maxGasRefund_, uint32 gasOverhead_) external {
        if (msg.sender != admin) revert NotAdmin();
        maxGasPrice = maxGasPrice_;
        maxGasRefund = maxGasRefund_;
        gasOverhead = gasOverhead_;
        emit GasCapsSet(maxGasPrice_, maxGasRefund_, gasOverhead_);
    }

    // ── Internal ────────────────────────────────────────────────────────

    /// The end of an operator's call: a ping, and the account pays back its gas.
    function _operatorDone(SpinAtlasAccount account, uint256 gasAtStart) internal {
        lastPingAt = uint64(block.timestamp);
        account.payOperator(payable(msg.sender), gasRefund(gasAtStart - gasleft(), _parentFeeOnce()));
    }

    /// This transaction's parent-chain fee the first time it is asked for in the transaction, then zero:
    /// the fee is paid once whatever the number of calls. The call's gas is capped: where the precompile
    /// is not native, its address holds an invalid opcode, which uses all the gas it is given.
    function _parentFeeOnce() internal returns (uint256 fee) {
        bytes32 slot = PARENT_FEE_PAID;
        uint256 paid;
        assembly ("memory-safe") {
            paid := tload(slot)
        }
        if (paid != 0) return 0;
        assembly ("memory-safe") {
            tstore(slot, 1)
        }
        (bool ok, bytes memory data) =
            ARB_GAS_INFO.staticcall{gas: 30_000}(abi.encodeWithSignature("getCurrentTxL1GasFees()"));
        return ok && data.length == 32 ? abi.decode(data, (uint256)) : 0;
    }
}
