// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SpinBotGuard, IERC6551Registry} from "../../src/bots/SpinBotGuard.sol";
import {IVenueAdapter} from "../../src/bots/IVenueAdapter.sol";
import {HyperliquidAdapter} from "../../src/bots/adapters/HyperliquidAdapter.sol";
import {SpinPerpsAccount, ICoreDepositWallet, ISpokePool} from "../../src/perps/SpinPerpsAccount.sol";
import {SpinPerpsFactory} from "../../src/perps/SpinPerpsFactory.sol";
import {SpinPerpsInbox, IERC6551RegistryAccount} from "../../src/perps/SpinPerpsInbox.sol";

contract Dollar is ERC20 {
    constructor(string memory name) ERC20(name, name) {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// HyperCore's CoreWriter: keeps each action and who sent it.
contract CoreWriterMock {
    bytes[] public actions;
    address[] public senders;

    function sendRawAction(bytes calldata data) external {
        actions.push(data);
        senders.push(msg.sender);
    }

    function count() external view returns (uint256) {
        return actions.length;
    }
}

contract CoreDepositWalletMock {
    IERC20 immutable usdc;
    address public lastSender;
    uint256 public lastAmount;
    uint32 public lastDex;

    constructor(IERC20 usdc_) {
        usdc = usdc_;
    }

    function deposit(uint256 amount, uint32 dex) external {
        usdc.transferFrom(msg.sender, address(this), amount);
        (lastSender, lastAmount, lastDex) = (msg.sender, amount, dex);
    }
}

/// Across's SpokePool: takes the deposit and keeps its arguments; `fill` plays the relayer on the other chain.
contract SpokePoolMock {
    struct Deposit {
        address depositor;
        address recipient;
        address inputToken;
        address outputToken;
        uint256 inputAmount;
        uint256 outputAmount;
        uint256 destinationChainId;
        address exclusiveRelayer;
        uint32 quoteTimestamp;
        uint32 fillDeadline;
        uint32 exclusivityParameter;
        bytes message;
    }

    Deposit public last;
    uint256 public deposits;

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
    ) external payable {
        IERC20(inputToken).transferFrom(msg.sender, address(this), inputAmount);
        last = Deposit(
            depositor,
            recipient,
            inputToken,
            outputToken,
            inputAmount,
            outputAmount,
            destinationChainId,
            exclusiveRelayer,
            quoteTimestamp,
            fillDeadline,
            exclusivityParameter,
            message
        );
        deposits++;
    }

    function fill(address recipient, Dollar token, uint256 amount, bytes calldata message) external {
        token.mint(recipient, amount);
        if (message.length > 0) {
            SpinPerpsInbox(recipient).handleV3AcrossMessage(address(token), amount, msg.sender, message);
        }
    }
}

contract Spinners721Mock {
    mapping(uint256 => address) public ownerOf;

    function isActive(uint256) external pure returns (bool) {
        return true;
    }

    function mint(address to, uint256 id) external {
        ownerOf[id] = to;
    }
}

/// A Spinner's token-bound account: says which token it is, and runs the calls it is given.
contract SpinnerAccountMock {
    uint256 immutable chainId;
    address immutable collection;
    uint256 immutable id;

    constructor(address collection_, uint256 id_) {
        (chainId, collection, id) = (block.chainid, collection_, id_);
    }

    function token() external view returns (uint256, address, uint256) {
        return (chainId, collection, id);
    }

    function execute(address to, uint256 value, bytes calldata data, uint8) external payable returns (bytes memory) {
        (bool ok, bytes memory out) = to.call{value: value}(data);
        if (!ok) {
            assembly {
                revert(add(out, 32), mload(out))
            }
        }
        return out;
    }

    receive() external payable {}
}

contract RegistryMock {
    mapping(uint256 => address) public accounts;

    function set(uint256 tokenId, address account_) external {
        accounts[tokenId] = account_;
    }

    function account(address, bytes32, uint256, address, uint256 tokenId) external view returns (address) {
        return accounts[tokenId];
    }
}

/// A venue that trades the dollar token against ETH at a fixed price, as the Uniswap adapter does on chain.
contract DollarShop is IVenueAdapter {
    Dollar immutable token;
    bytes32 public constant ROUTE = keccak256("shop");
    uint256 constant PER_ETH = 2_000e6;

    constructor(Dollar token_) {
        token = token_;
    }

    function plan(address, bytes calldata params) external view returns (Call[] memory calls, Route memory route) {
        (bool buy, uint256 amount) = abi.decode(params, (bool, uint256));
        route = Route(address(token), ROUTE, false);
        if (buy) {
            calls = new Call[](1);
            calls[0] = Call(address(this), amount, abi.encodeCall(this.buy, ()));
        } else {
            calls = new Call[](2);
            calls[0] = Call(address(token), 0, abi.encodeCall(IERC20.approve, (address(this), amount)));
            calls[1] = Call(address(this), 0, abi.encodeCall(this.sell, (amount)));
        }
    }

    function buy() external payable {
        token.mint(msg.sender, (msg.value * PER_ETH) / 1 ether);
    }

    function sell(uint256 amount) external {
        token.transferFrom(msg.sender, address(this), amount);
        (bool ok,) = msg.sender.call{value: (amount * 1 ether) / PER_ETH}("");
        require(ok);
    }

    receive() external payable {}
}

contract SpinPerpsTest is Test {
    address constant CORE_WRITER = 0x3333333333333333333333333333333333333333;
    address constant USDC_SYSTEM = 0x2000000000000000000000000000000000000000;
    uint256 constant HOME_CHAIN = 4663;
    uint256 constant TOKEN_ID = 11;
    /// The route of the shop below: the one the adapter is given.
    bytes32 constant ROUTE = keccak256("shop");
    /// When the tests start. Spelled out: with the IR pipeline, `block.timestamp` read after a warp can be the earlier one.
    uint256 constant T0 = 1_800_000_000;

    Dollar usdc = new Dollar("USDC");
    Dollar usdg = new Dollar("USDG");
    CoreWriterMock core = CoreWriterMock(CORE_WRITER);
    CoreDepositWalletMock wallet = new CoreDepositWalletMock(usdc);
    SpokePoolMock spoke = new SpokePoolMock();
    Spinners721Mock spinners = new Spinners721Mock();
    RegistryMock registry = new RegistryMock();

    SpinPerpsFactory factory;
    SpinPerpsAccount perps;
    SpinPerpsInbox inbox;
    HyperliquidAdapter adapter;
    SpinBotGuard guard;
    DollarShop shop;
    SpinnerAccountMock account;

    address admin = makeAddr("admin");
    address payable treasury = payable(makeAddr("treasury"));
    address operator = makeAddr("operator");
    address holder = makeAddr("holder");
    address stranger = makeAddr("stranger");
    address agent = makeAddr("agent");
    address builder = makeAddr("builder");
    address accountImpl = makeAddr("accountImpl");

    function setUp() public {
        vm.etch(CORE_WRITER, address(new CoreWriterMock()).code);
        vm.warp(T0);

        vm.startPrank(admin);
        inbox = new SpinPerpsInbox(
            address(spoke), usdg, IERC6551RegistryAccount(address(registry)), accountImpl, address(spinners)
        );
        inbox.setTreasury(treasury);
        factory = new SpinPerpsFactory(
            address(
                new SpinPerpsAccount(
                    usdc, ICoreDepositWallet(address(wallet)), ISpokePool(address(spoke)), HOME_CHAIN, address(usdg), address(inbox)
                )
            )
        );
        factory.setTreasury(treasury);
        factory.setOperator(operator, true);
        factory.setBuilder(builder, 100);
        adapter = new HyperliquidAdapter(
            address(spoke), address(usdg), inbox, 999, address(usdc), address(factory), factory.implementation(), ROUTE, address(spinners)
        );
        vm.stopPrank();
        perps = SpinPerpsAccount(factory.create(TOKEN_ID));

        account = new SpinnerAccountMock(address(spinners), TOKEN_ID);
        registry.set(TOKEN_ID, address(account));
        spinners.mint(holder, TOKEN_ID);
        guard = new SpinBotGuard(
            IERC6551Registry(address(registry)), accountImpl, address(spinners), admin, treasury, 50, 1 gwei, 0.001 ether, 0, 0
        );
        shop = new DollarShop(usdg);
        vm.deal(address(shop), 100 ether);
        vm.startPrank(admin);
        guard.addVenue(address(adapter));
        guard.addVenue(address(shop));
        guard.setOperator(operator, true);
        vm.stopPrank();
        vm.prank(holder);
        guard.configure(address(account), SpinBotGuard.Limits(1 ether, 5 ether, uint64(T0 + 30 days)));
        vm.deal(address(account), 10 ether);
    }

    function _action(uint24 id, bytes memory fields) internal pure returns (bytes memory) {
        return abi.encodePacked(uint8(1), id, fields);
    }

    function _out(uint256 amount, uint256 outputAmount) internal pure returns (bytes memory) {
        return abi.encode(
            HyperliquidAdapter.Params(false, amount, outputAmount, address(7), uint32(T0), uint32(T0 + 1 hours), 3)
        );
    }

    function _home() internal pure returns (bytes memory) {
        return abi.encode(HyperliquidAdapter.Params(true, 0, 0, address(0), 0, 0, 0));
    }

    // ── The factory ─────────────────────────────────────────────────────

    function test_account_address_follows_from_the_token_id() public {
        assertEq(address(perps), factory.accountOf(TOKEN_ID));
        assertEq(perps.tokenId(), TOKEN_ID);
        assertEq(address(perps.factory()), address(factory));
        // The adapter on the home chain finds the same address from the factory and its implementation.
        assertEq(adapter.perpsAccountOf(TOKEN_ID), address(perps));
        assertTrue(factory.accountOf(12) != address(perps));

        // Anyone creates one; creating it again changes nothing.
        vm.prank(stranger);
        assertEq(factory.create(TOKEN_ID), address(perps));
        vm.prank(stranger);
        address other = factory.create(12);
        assertEq(SpinPerpsAccount(other).tokenId(), 12);
    }

    function test_account_is_set_once_and_by_the_factory_only() public {
        // The factory sets it in the transaction that creates it; no one sets it again.
        vm.expectRevert(SpinPerpsAccount.AlreadyInitialized.selector);
        perps.initialize(99);
        vm.prank(address(factory));
        vm.expectRevert(SpinPerpsAccount.AlreadyInitialized.selector);
        perps.initialize(99);
        // The implementation itself is no one's account: it cannot be set, and no one operates it.
        SpinPerpsAccount impl = SpinPerpsAccount(factory.implementation());
        vm.prank(stranger);
        vm.expectRevert(SpinPerpsAccount.AlreadyInitialized.selector);
        impl.initialize(99);
        vm.prank(operator);
        vm.expectRevert();
        impl.setUp(agent);
    }

    function test_only_the_admin_sets_operators_and_the_builder() public {
        vm.expectRevert();
        factory.setOperator(stranger, true);
        vm.expectRevert();
        factory.setBuilder(stranger, 1000);
    }

    // ── HyperCore ───────────────────────────────────────────────────────

    function test_setUp_adds_the_api_wallet_and_approves_the_builder_fee() public {
        vm.expectRevert(SpinPerpsAccount.NotOperator.selector);
        perps.setUp(agent);

        vm.prank(operator);
        perps.setUp(agent);
        assertEq(core.count(), 2);
        assertEq(core.actions(0), _action(9, abi.encode(agent, "")));
        assertEq(core.actions(1), _action(12, abi.encode(uint64(100), builder)));
        // HyperCore sees the account itself as the sender: its address is its HyperCore account.
        assertEq(core.senders(0), address(perps));

        // With no builder set, only the API wallet.
        vm.prank(admin);
        factory.setBuilder(address(0), 0);
        vm.prank(operator);
        perps.setUp(agent);
        assertEq(core.count(), 3);
    }

    function test_toCore_deposits_exactly_the_amount_and_leaves_no_approval() public {
        usdc.mint(address(perps), 150e6);
        vm.expectRevert(SpinPerpsAccount.NotOperator.selector);
        perps.toCore(100e6, 0);

        vm.prank(operator);
        perps.toCore(100e6, 0);
        assertEq(wallet.lastSender(), address(perps));
        assertEq(wallet.lastAmount(), 100e6);
        assertEq(wallet.lastDex(), 0);
        assertEq(usdc.balanceOf(address(perps)), 50e6);
        assertEq(usdc.allowance(address(perps), address(wallet)), 0);
    }

    function test_fromCore_moves_perps_to_spot_then_spot_to_this_contract() public {
        vm.prank(operator);
        perps.fromCore(75e6, 75e6);
        assertEq(core.actions(0), _action(7, abi.encode(uint64(75e6), false)));
        // The only destination is USDC's own system address, which pays this contract on HyperEVM; spot amounts have 8 decimals.
        assertEq(core.actions(1), _action(6, abi.encode(USDC_SYSTEM, uint64(0), uint64(75e8))));

        // Either part alone.
        vm.prank(operator);
        perps.fromCore(0, 10e6);
        assertEq(core.count(), 3);
        assertEq(core.actions(2), _action(6, abi.encode(USDC_SYSTEM, uint64(0), uint64(10e8))));
    }

    function test_moves_between_its_own_balances_only_and_sets_its_own_mode() public {
        vm.startPrank(operator);
        perps.sendToSelf(0, 3, 50e6);
        perps.setAbstraction(2);
        vm.stopPrank();
        assertEq(
            core.actions(0), _action(13, abi.encode(address(perps), address(0), uint32(0), uint32(3), uint64(0), uint64(50e6)))
        );
        assertEq(core.actions(1), _action(16, abi.encode(address(perps), uint8(2))));

        vm.startPrank(stranger);
        vm.expectRevert(SpinPerpsAccount.NotOperator.selector);
        perps.sendToSelf(0, 3, 50e6);
        vm.expectRevert(SpinPerpsAccount.NotOperator.selector);
        perps.setAbstraction(2);
        vm.stopPrank();
    }

    // ── Home ────────────────────────────────────────────────────────────

    function test_sendHome_goes_to_the_inbox_with_the_token_id_and_nowhere_else() public {
        usdc.mint(address(perps), 100e6 + 10_000); // the transfer and the gas fee
        vm.prank(operator);
        perps.sendHome(100e6, 99_930_000, address(7), uint32(T0), uint32(T0 + 1 hours), 3);

        (
            address depositor,
            address recipient,
            address inputToken,
            address outputToken,
            uint256 inputAmount,
            uint256 outputAmount,
            uint256 chain,
            address relayer,,,,
            bytes memory message
        ) = spoke.last();
        assertEq(depositor, address(perps), "an unfilled transfer comes back to the account");
        assertEq(recipient, address(inbox));
        assertEq(inputToken, address(usdc));
        assertEq(outputToken, address(usdg));
        assertEq(inputAmount, 100e6);
        assertEq(outputAmount, 99_930_000);
        assertEq(chain, HOME_CHAIN);
        assertEq(relayer, address(7));
        assertEq(message, abi.encode(TOKEN_ID));
        assertEq(usdc.balanceOf(address(perps)), 0);
        assertEq(usdc.allowance(address(perps), address(spoke)), 0);
    }

    function test_sendHome_bounds_the_relay_fee_at_every_size() public {
        usdc.mint(address(perps), 2_000e6);
        vm.startPrank(operator);
        // 1% of 1,000 and the flat 0.1: at least 989.9 must arrive, and never more than was sent.
        vm.expectRevert(SpinPerpsAccount.RelayFeeTooHigh.selector);
        perps.sendHome(1_000e6, 989_899_999, address(0), 0, 0, 0);
        vm.expectRevert(SpinPerpsAccount.OutputOverInput.selector);
        perps.sendHome(1_000e6, 1_000e6 + 1, address(0), 0, 0, 0);
        perps.sendHome(1_000e6, 989_900_000, address(0), 0, 0, 0);

        // No small parts: under the minimum nothing is sent, so the flat part is never most of a transfer.
        vm.expectRevert(SpinPerpsAccount.UnderMinimum.selector);
        perps.sendHome(505_050, 0, address(0), 0, 0, 0);
        vm.expectRevert(SpinPerpsAccount.UnderMinimum.selector);
        perps.sendHome(5e6 - 1, 5e6 - 1, address(0), 0, 0, 0);
        // At the minimum: 1% and the flat 0.1 of 5.
        vm.expectRevert(SpinPerpsAccount.RelayFeeTooHigh.selector);
        perps.sendHome(5e6, 4_849_999, address(0), 0, 0, 0);
        perps.sendHome(5e6, 4_850_000, address(0), 0, 0, 0);
        vm.stopPrank();

        // The admin changes the bounds, for every account; no one else does, and never over the whole amount.
        vm.expectRevert();
        factory.setRelayFee(10, 0, 0);
        vm.startPrank(admin);
        vm.expectRevert(SpinPerpsFactory.RelayFeeOverAll.selector);
        factory.setRelayFee(10_001, 0, 0);
        factory.setRelayFee(10, 100_000, 50e6);
        vm.stopPrank();
        vm.startPrank(operator);
        vm.expectRevert(SpinPerpsAccount.UnderMinimum.selector);
        perps.sendHome(50e6 - 1, 49e6, address(0), 0, 0, 0);
        vm.expectRevert(SpinPerpsAccount.RelayFeeTooHigh.selector);
        perps.sendHome(500e6, 499_399_999, address(0), 0, 0, 0);
        perps.sendHome(500e6, 499_400_000, address(0), 0, 0, 0);
        vm.stopPrank();
    }

    function test_sendHome_pays_the_operator_the_gas_fee_once_a_transfer() public {
        usdc.mint(address(perps), 100e6);
        assertEq(factory.gasFee(), 10_000);
        vm.prank(operator);
        perps.sendHome(50e6, 49_900_000, address(0), 0, 0, 0);
        assertEq(usdc.balanceOf(operator), 10_000, "0.01 USDC to the operator that called");
        assertEq(usdc.balanceOf(address(perps)), 50e6 - 10_000);
        (,,,, uint256 inputAmount,,,,,,,) = spoke.last();
        assertEq(inputAmount, 50e6, "the transfer itself is whole");

        // Only with a transfer of the minimum or more: a small transfer pays no fee, because it is not sent.
        vm.prank(operator);
        vm.expectRevert(SpinPerpsAccount.UnderMinimum.selector);
        perps.sendHome(1e6, 1e6, address(0), 0, 0, 0);
        assertEq(usdc.balanceOf(operator), 10_000);

        // Not enough left for the transfer and the fee: nothing is sent.
        vm.prank(operator);
        vm.expectRevert();
        perps.sendHome(50e6, 49_900_000, address(0), 0, 0, 0);

        // The admin sets it, and no one else; none while zero. No fee in the idle path.
        vm.expectRevert();
        factory.setGasFee(1);
        vm.prank(admin);
        factory.setGasFee(0);
        vm.prank(operator);
        perps.sendHome(20e6, 19_700_000, address(0), 0, 0, 0);
        assertEq(usdc.balanceOf(operator), 10_000);
        vm.prank(admin);
        factory.setGasFee(10_000);
        vm.warp(T0 + 7 days);
        vm.prank(stranger);
        perps.sendHomeWhenIdle(20e6);
        assertEq(usdc.balanceOf(stranger), 0);
        assertEq(usdc.balanceOf(operator), 10_000);
    }

    function test_a_flat_fee_over_the_amount_sends_nothing() public {
        usdc.mint(address(perps), 100e6);
        vm.prank(admin);
        factory.setRelayFee(0, 10e6, 1e6);
        vm.prank(operator);
        vm.expectRevert(SpinPerpsAccount.RelayFeeTooHigh.selector);
        perps.sendHome(5e6, 0, address(0), 0, 0, 0);
    }

    function test_only_operators_while_the_factory_is_pinged() public {
        usdc.mint(address(perps), 100e6);
        // An operator call on an account is not what keeps it closed: the factory's ping is.
        vm.warp(T0 + 7 days - 1);
        assertFalse(perps.idle());
        vm.startPrank(stranger);
        vm.expectRevert(SpinPerpsAccount.NotOperator.selector);
        perps.fromCore(100e6, 100e6);
        vm.expectRevert(SpinPerpsAccount.NotIdle.selector);
        perps.sendHomeWhenIdle(100e6);
        vm.expectRevert(SpinPerpsAccount.NotOperator.selector);
        perps.sendHome(100e6, 99e6, address(0), 0, 0, 0);
        vm.expectRevert(SpinPerpsFactory.NotOperator.selector);
        factory.ping();
        vm.stopPrank();

        // One ping, by an operator or the admin, closes every account for another period: one made long ago, and one made now.
        vm.prank(operator);
        factory.ping();
        address fresh = factory.create(77);
        vm.warp(T0 + 14 days - 2);
        assertFalse(perps.idle());
        assertFalse(SpinPerpsAccount(fresh).idle());
        vm.prank(stranger);
        vm.expectRevert(SpinPerpsAccount.NotIdle.selector);
        perps.sendHomeWhenIdle(100e6);
        vm.prank(admin);
        factory.ping();
        assertEq(factory.lastPingAt(), T0 + 14 days - 2);
    }

    function test_anyone_brings_the_money_home_once_the_factory_is_idle_on_fixed_terms() public {
        usdc.mint(address(perps), 100e6);
        vm.warp(T0 + 7 days);
        assertTrue(perps.idle());
        vm.startPrank(stranger);
        perps.fromCore(100e6, 100e6);
        perps.sendHomeWhenIdle(100e6);
        // Only home, and nothing else: no terms of the caller's, no deposit into HyperCore, no API wallet.
        vm.expectRevert(SpinPerpsAccount.NotOperator.selector);
        perps.sendHome(1e6, 0, stranger, 0, 0, 0);
        vm.expectRevert(SpinPerpsAccount.NotOperator.selector);
        perps.toCore(1, 0);
        vm.expectRevert(SpinPerpsAccount.NotOperator.selector);
        perps.setUp(stranger);
        vm.expectRevert(SpinPerpsAccount.UnderMinimum.selector);
        perps.sendHomeWhenIdle(1e6);
        vm.stopPrank();

        (
            address depositor,
            address recipient,,,
            uint256 inputAmount,
            uint256 outputAmount,,
            address relayer,
            uint32 quoteTimestamp,
            uint32 fillDeadline,
            uint32 exclusivity,
            bytes memory message
        ) = spoke.last();
        assertEq(depositor, address(perps));
        assertEq(recipient, address(inbox));
        assertEq(message, abi.encode(TOKEN_ID));
        assertEq(inputAmount, 100e6);
        assertEq(outputAmount, 100e6 - 1e6 - 100_000, "the amount less the largest relay fee");
        assertEq(relayer, address(0), "any relayer");
        assertEq(exclusivity, 0);
        assertEq(quoteTimestamp, T0 + 7 days);
        assertEq(fillDeadline, T0 + 7 days + 2 hours);
    }

    function test_removed_operators_leave_the_accounts_closed_until_the_idle_period_ends() public {
        usdc.mint(address(perps), 100e6);
        vm.prank(admin);
        factory.setOperator(operator, false);
        vm.prank(operator);
        vm.expectRevert(SpinPerpsAccount.NotOperator.selector);
        perps.sendHome(100e6, 99e6, address(0), 0, 0, 0);
        vm.prank(stranger);
        vm.expectRevert(SpinPerpsAccount.NotIdle.selector);
        perps.sendHomeWhenIdle(100e6);
    }

    function test_fromCore_reverts_on_an_amount_too_large_to_scale() public {
        vm.prank(operator);
        vm.expectRevert();
        perps.fromCore(0, type(uint64).max);
    }

    function test_a_clone_of_another_factory_is_not_this_factorys_account() public {
        SpinPerpsFactory other = new SpinPerpsFactory(factory.implementation());
        address theirs = other.create(TOKEN_ID);
        assertTrue(theirs != address(perps));
        assertTrue(theirs != adapter.perpsAccountOf(TOKEN_ID));
        // This factory's operator is no operator there.
        vm.prank(operator);
        vm.expectRevert(SpinPerpsAccount.NotOperator.selector);
        SpinPerpsAccount(theirs).setUp(agent);
    }

    function test_the_admin_cannot_withdraw_the_accounts_usdc() public {
        usdc.mint(address(perps), 100e6);
        Dollar other = new Dollar("OTHER");
        other.mint(address(perps), 5e6);

        vm.startPrank(admin);
        vm.expectRevert(SpinPerpsAccount.UsdcStays.selector);
        perps.withdrawToken(address(usdc), 100e6);
        perps.withdrawToken(address(other), 5e6);
        vm.stopPrank();
        assertEq(other.balanceOf(treasury), 5e6);
        assertEq(usdc.balanceOf(address(perps)), 100e6);

        vm.prank(stranger);
        vm.expectRevert(SpinPerpsAccount.NotAdmin.selector);
        perps.withdrawToken(address(other), 0);
    }

    // ── The inbox ───────────────────────────────────────────────────────

    function test_inbox_holds_each_amount_for_its_spinner() public {
        vm.expectRevert(SpinPerpsInbox.NotSpokePool.selector);
        inbox.handleV3AcrossMessage(address(usdg), 1, address(0), abi.encode(TOKEN_ID));
        vm.prank(address(spoke));
        vm.expectRevert(SpinPerpsInbox.WrongToken.selector);
        inbox.handleV3AcrossMessage(address(usdc), 1, address(0), abi.encode(TOKEN_ID));

        spoke.fill(address(inbox), usdg, 60e6, abi.encode(TOKEN_ID));
        spoke.fill(address(inbox), usdg, 40e6, abi.encode(TOKEN_ID));
        spoke.fill(address(inbox), usdg, 7e6, abi.encode(uint256(12)));
        assertEq(inbox.owed(TOKEN_ID), 100e6);
        assertEq(inbox.totalOwed(), 107e6);

        // Not a Spinner's account: an address with no code, and a contract that only says it is one.
        vm.prank(stranger);
        vm.expectRevert();
        inbox.claim();
        SpinnerAccountMock fake = new SpinnerAccountMock(address(spinners), TOKEN_ID);
        vm.prank(address(fake));
        vm.expectRevert(SpinPerpsInbox.NotSpinnerAccount.selector);
        inbox.claim();

        vm.prank(address(account));
        assertEq(inbox.claim(), 100e6);
        assertEq(usdg.balanceOf(address(account)), 100e6);
        assertEq(inbox.owed(TOKEN_ID), 0);
        assertEq(inbox.totalOwed(), 7e6);
        // Nothing left: a second claim moves nothing.
        vm.prank(address(account));
        assertEq(inbox.claim(), 0);
    }

    function test_inbox_admin_takes_only_what_no_spinner_is_owed() public {
        spoke.fill(address(inbox), usdg, 100e6, abi.encode(TOKEN_ID));
        usdg.mint(address(inbox), 3e6); // sent with no message

        vm.startPrank(admin);
        vm.expectRevert(SpinPerpsInbox.OwedToSpinners.selector);
        inbox.withdrawToken(address(usdg), 100e6);
        assertEq(inbox.withdrawExcess(), 3e6);
        assertEq(inbox.withdrawExcess(), 0);
        vm.stopPrank();
        assertEq(usdg.balanceOf(treasury), 3e6);
        assertEq(usdg.balanceOf(address(inbox)), 100e6);

        vm.prank(stranger);
        vm.expectRevert(SpinPerpsInbox.NotAdmin.selector);
        inbox.withdrawExcess();
    }

    // ── Through the guard ───────────────────────────────────────────────

    function test_guard_margin_goes_out_and_comes_home_with_the_fee_each_way() public {
        // In: the bot buys the dollar token (the guard's fee on the ETH spent), then sends it to the perps account.
        vm.startPrank(operator);
        guard.trade(address(account), shop, abi.encode(true, 0.1 ether));
        assertEq(treasury.balance, 0.0005 ether, "0.5% of the ETH spent");
        assertEq(usdg.balanceOf(address(account)), 200e6);
        guard.trade(address(account), adapter, _out(200e6, 199_860_000));
        vm.stopPrank();

        (address depositor, address recipient,, address outputToken, uint256 inputAmount,, uint256 chain,,,,, bytes memory message)
        = spoke.last();
        assertEq(depositor, address(account));
        assertEq(recipient, address(perps), "the Spinner's own perps account");
        assertEq(outputToken, address(usdc));
        assertEq(inputAmount, 200e6);
        assertEq(chain, 999);
        assertEq(message.length, 0);
        assertEq(usdg.balanceOf(address(account)), 0);
        assertEq(usdg.allowance(address(account), address(spoke)), 0);
        assertEq(guard.credit(address(account), address(usdg), ROUTE), 0);

        // Home: Across pays the inbox, the account claims, and the bot sells (the guard's fee on the ETH that comes in).
        spoke.fill(address(inbox), usdg, 220e6, abi.encode(TOKEN_ID));
        uint256 ethBefore = address(account).balance;
        vm.startPrank(operator);
        guard.trade(address(account), adapter, _home());
        assertEq(usdg.balanceOf(address(account)), 220e6);
        assertEq(guard.credit(address(account), address(usdg), ROUTE), 220e6);
        guard.trade(address(account), shop, abi.encode(false, 220e6));
        vm.stopPrank();
        assertEq(address(account).balance - ethBefore, 0.11 ether - 0.00055 ether);
        assertEq(treasury.balance, 0.0005 ether + 0.00055 ether);
    }

    function test_guard_sends_only_the_dollar_token_the_bot_bought() public {
        // The holder's own dollar token in the account is not the bot's to send.
        usdg.mint(address(account), 500e6);
        bytes memory all = _out(500e6, 499e6);
        bytes memory oneMore = _out(100e6 + 1, 99e6);
        bytes memory bought = _out(100e6, 99e6);
        vm.startPrank(operator);
        vm.expectRevert(SpinBotGuard.NoCredit.selector);
        guard.trade(address(account), adapter, all);

        guard.trade(address(account), shop, abi.encode(true, 0.05 ether));
        vm.expectRevert(SpinBotGuard.NoCredit.selector);
        guard.trade(address(account), adapter, oneMore);
        guard.trade(address(account), adapter, bought);
        vm.stopPrank();
        assertEq(usdg.balanceOf(address(account)), 500e6);
    }

    function test_adapter_bounds_the_relay_fee_and_fixes_the_recipient_and_the_route() public {
        bytes memory tooLittle = _out(1_000e6, 989_899_999);
        vm.expectRevert(HyperliquidAdapter.RelayFeeTooHigh.selector);
        adapter.plan(address(account), tooLittle);
        bytes memory tooMuch = _out(1_000e6, 1_000e6 + 1);
        vm.expectRevert(HyperliquidAdapter.OutputOverInput.selector);
        adapter.plan(address(account), tooMuch);
        // No small parts, and no transfer of nothing.
        bytes memory small = _out(505_050, 0);
        vm.expectRevert(HyperliquidAdapter.UnderMinimum.selector);
        adapter.plan(address(account), small);
        bytes memory nothing = _out(0, 0);
        vm.expectRevert(HyperliquidAdapter.UnderMinimum.selector);
        adapter.plan(address(account), nothing);

        (IVenueAdapter.Call[] memory calls, IVenueAdapter.Route memory route) =
            adapter.plan(address(account), _out(1_000e6, 989_900_000));
        assertEq(calls.length, 3);
        assertEq(calls[0].target, address(usdg));
        assertEq(calls[1].target, address(spoke));
        assertEq(calls[2].target, address(usdg));
        assertEq(calls[2].data, abi.encodeCall(IERC20.approve, (address(spoke), 0)), "the approval ends at zero");
        assertEq(calls[0].value + calls[1].value + calls[2].value, 0);
        assertEq(route.token, address(usdg));
        assertEq(route.id, ROUTE, "the adapter's one route, not the caller's");
        assertFalse(route.open);
        assertEq(
            calls[1].data,
            abi.encodeCall(
                ISpokePool.depositV3,
                (
                    address(account),
                    address(perps),
                    address(usdg),
                    address(usdc),
                    1_000e6,
                    989_900_000,
                    999,
                    address(7),
                    uint32(T0),
                    uint32(T0 + 1 hours),
                    3,
                    ""
                )
            )
        );

        // The admin changes the bounds and the route; no one else does.
        vm.expectRevert();
        adapter.setRelayFee(10, 0, 0);
        vm.expectRevert();
        adapter.setRoute(bytes32(uint256(1)));
        vm.startPrank(admin);
        vm.expectRevert(HyperliquidAdapter.RelayFeeOverAll.selector);
        adapter.setRelayFee(10_001, 0, 0);
        adapter.setRelayFee(10, 100_000, 50e6);
        adapter.setRoute(bytes32(uint256(1)));
        vm.stopPrank();
        bytes memory nowTooLittle = _out(1_000e6, 998_899_999);
        vm.expectRevert(HyperliquidAdapter.RelayFeeTooHigh.selector);
        adapter.plan(address(account), nowTooLittle);
        bytes memory nowSmall = _out(50e6 - 1, 49e6);
        vm.expectRevert(HyperliquidAdapter.UnderMinimum.selector);
        adapter.plan(address(account), nowSmall);
        (, route) = adapter.plan(address(account), _out(1_000e6, 998_900_000));
        assertEq(route.id, bytes32(uint256(1)));
    }

    function test_only_accounts_of_the_adapters_collection_trade_through_it() public {
        assertEq(adapter.collection(), address(spinners));
        // The account of the same token id in another collection: its money would reach the first collection's perps account.
        SpinnerAccountMock other = new SpinnerAccountMock(makeAddr("another collection"), TOKEN_ID);
        vm.expectRevert(HyperliquidAdapter.NotThisCollection.selector);
        adapter.plan(address(other), _out(1_000e6, 998_900_000));
        vm.expectRevert(HyperliquidAdapter.NotThisCollection.selector);
        adapter.plan(address(other), _home());
    }

    function test_a_claim_of_nothing_is_no_trade() public {
        // With nothing owed, the trade reverts: it cannot be repeated for its gas refund.
        bytes memory home = _home();
        vm.prank(operator);
        vm.expectRevert(HyperliquidAdapter.NothingOwed.selector);
        guard.trade(address(account), adapter, home);

        // A fill of nothing changes nothing, and still no claim.
        spoke.fill(address(inbox), usdg, 0, abi.encode(TOKEN_ID));
        assertEq(inbox.totalOwed(), 0);
        vm.prank(operator);
        vm.expectRevert(HyperliquidAdapter.NothingOwed.selector);
        guard.trade(address(account), adapter, home);
    }

    function test_with_zero_limits_the_bot_cannot_claim_and_the_holder_can() public {
        spoke.fill(address(inbox), usdg, 50e6, abi.encode(TOKEN_ID));
        vm.prank(holder);
        guard.configure(address(account), SpinBotGuard.Limits(0, 0, uint64(T0 + 30 days)));
        bytes memory home = _home();
        vm.prank(operator);
        vm.expectRevert(SpinBotGuard.NotEnabled.selector);
        guard.trade(address(account), adapter, home);
        vm.prank(holder);
        account.execute(address(inbox), 0, abi.encodeCall(SpinPerpsInbox.claim, ()), 0);
        assertEq(usdg.balanceOf(address(account)), 50e6);
    }

    function test_many_trades_at_once_each_on_its_own() public {
        vm.prank(operator);
        guard.trade(address(account), shop, abi.encode(true, 0.1 ether));
        SpinBotGuard.Trade[] memory trades = new SpinBotGuard.Trade[](2);
        trades[0] = SpinBotGuard.Trade(address(account), adapter, _out(120e6, 119e6));
        trades[1] = SpinBotGuard.Trade(address(account), adapter, _out(120e6, 119e6)); // over the 80 left
        vm.prank(operator);
        bool[] memory ok = guard.tradeMany(trades);
        assertTrue(ok[0]);
        assertFalse(ok[1]);
        assertEq(usdg.balanceOf(address(account)), 80e6);
        assertEq(spoke.deposits(), 1);
    }

    function test_inbox_reads_the_token_id_from_the_message() public {
        // Too short: the fill fails, and Across refunds the sender on the other chain.
        vm.prank(address(spoke));
        vm.expectRevert();
        inbox.handleV3AcrossMessage(address(usdg), 1e6, address(0), hex"0b");
        // Longer: the first word.
        usdg.mint(address(inbox), 1e6);
        vm.prank(address(spoke));
        inbox.handleV3AcrossMessage(address(usdg), 1e6, address(0), abi.encode(TOKEN_ID, uint256(99)));
        assertEq(inbox.owed(TOKEN_ID), 1e6);
    }

    function test_eth_sent_by_mistake_goes_to_the_treasury_only() public {
        vm.deal(address(inbox), 1 ether);
        vm.prank(stranger);
        vm.expectRevert(SpinPerpsInbox.NotAdmin.selector);
        inbox.withdrawEth(1 ether);
        vm.prank(admin);
        inbox.withdrawEth(1 ether);
        assertEq(treasury.balance, 1 ether);
    }

    function test_a_stopped_guard_stops_the_way_out_but_the_holder_still_claims() public {
        spoke.fill(address(inbox), usdg, 50e6, abi.encode(TOKEN_ID));
        vm.prank(admin);
        guard.setPaused(true);
        bytes memory home = _home();
        vm.prank(operator);
        vm.expectRevert(SpinBotGuard.Paused.selector);
        guard.trade(address(account), adapter, home);

        // The holder runs the claim from the account directly.
        vm.prank(holder);
        account.execute(address(inbox), 0, abi.encodeCall(SpinPerpsInbox.claim, ()), 0);
        assertEq(usdg.balanceOf(address(account)), 50e6);
    }
}
