// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC6551Registry} from "../../src/bots/SpinBotGuard.sol";
import {SpinBotGuardV2 as SpinBotGuard, IGuardState} from "../../src/bots/SpinBotGuardV2.sol";
import {OrbioAdapter, IOrbioExchange, IOrbioV3Factory} from "../../src/bots/adapters/OrbioAdapter.sol";
import {UniswapAdapter} from "../../src/bots/adapters/UniswapAdapter.sol";
import {IVenueAdapter} from "../../src/bots/IVenueAdapter.sol";
import {IERC20} from "../../src/interfaces/IERC20.sol";
import {Spinners} from "../../src/collection/Spinners.sol";
import {IRootHolderRegistry} from "../../src/utils/RootHolder.sol";

interface ITokenboundPermissionsOrbio {
    function setPermissions(address[] calldata callers, bool[] calldata permissions) external;
}

interface IRegistryCreateAccountOrbio {
    function createAccount(
        address implementation,
        bytes32 salt,
        uint256 chainId,
        address tokenContract,
        uint256 tokenId
    ) external returns (address);
}

interface IOrbioQuote {
    struct Quote {
        uint256 creditOut;
        uint256 usdgSpent;
        uint256 feeAtoms;
        uint256 fills;
        uint8 reason;
    }

    function getActivationQuote(uint256 usdgIn, uint256 maxFills)
        external
        view
        returns (Quote memory, uint256 creditedAtoms, uint256 activationFeeAtoms);
}

/// An account of another collection.
contract OtherAccount {
    function token() external view returns (uint256, address, uint256) {
        return (block.chainid, address(0xBEEF), 1);
    }
}

/**
 * OrbioAdapter on a fork of Robinhood Chain, against ORBIO's exchange and CREDIT, through the
 * second guard: a Spinner's account tops up its holder's ORBIO balance with its ETH, and the
 * balance goes to whoever holds the Spinner at the trade.
 *
 *   RPC_URL=<rpc> forge test --match-contract OrbioAdapterFork -vv
 */
contract OrbioAdapterFork is Test {
    IERC6551Registry constant REGISTRY = IERC6551Registry(0x000000006551c19487814612e58FE06813775758);
    address constant ACCOUNT_V3 = 0x41C8f39463A868d3A88af00cd0fe7102F30E44eC;
    uint256 constant PINNED_BLOCK = 140_399_000;

    /// The UniswapAdapter live on the guard (deployments/4663.json), and the V3 factory of its router's pools.
    address constant UNISWAP_ADAPTER = 0x0252A0bE4196fdF25721D954a093FBF0c60aabF3;
    address constant V3_FACTORY = 0x1f7d7550B1b028f7571E69A784071F0205FD2EfA;
    /// ORBIO on Robinhood Chain, and the token its exchange is paid in.
    address constant EXCHANGE = 0x6951fFd32630b05e06F50062AEA801625A58eBC0;
    address constant CREDIT = 0xE33322DA1380e61E5Ae5DfB21e7f62924c73004C;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    uint24 constant USDG_FEE = 100;
    bytes32 constant ACTIVATED = keccak256("Activated(uint256,address,bytes32,uint256)");

    SpinBotGuard guard;
    OrbioAdapter orbio;
    Spinners spinners;
    address account;
    address admin = makeAddr("admin");
    address treasury = makeAddr("treasury");
    address operator = makeAddr("operator");
    address holder = makeAddr("holder");
    address buyer = makeAddr("buyer");

    function setUp() public {
        string memory rpc = vm.envOr("RPC_URL", string(""));
        if (bytes(rpc).length == 0) return; // every test below skips
        vm.createSelectFork(rpc, PINNED_BLOCK);
        vm.etch(0x000000000000000000000000000000000000006C, "");

        spinners = new Spinners(
            "Spinners", "SPIN", 7777, admin, payable(treasury), 500, "ipfs://art/", address(REGISTRY), ACCOUNT_V3
        );
        vm.prank(admin);
        spinners.setMintOpen(true);
        vm.startPrank(holder);
        spinners.mint(1);
        spinners.activate(1);
        vm.stopPrank();
        account = IRegistryCreateAccountOrbio(address(REGISTRY))
            .createAccount(ACCOUNT_V3, bytes32(0), block.chainid, address(spinners), 1);
        vm.deal(account, 1 ether);

        guard = new SpinBotGuard(
            REGISTRY,
            ACCOUNT_V3,
            address(spinners),
            admin,
            treasury,
            50,
            1 gwei,
            0.001 ether,
            110_000,
            80_000,
            IGuardState(address(0))
        );
        orbio = new OrbioAdapter(
            UniswapAdapter(payable(UNISWAP_ADAPTER)),
            IOrbioExchange(EXCHANGE),
            USDG,
            USDG_FEE,
            IOrbioV3Factory(V3_FACTORY),
            address(spinners),
            IRootHolderRegistry(address(REGISTRY)),
            ACCOUNT_V3,
            admin
        );
        vm.startPrank(admin);
        guard.setOperator(operator, true);
        guard.addVenue(address(orbio));
        vm.stopPrank();

        vm.startPrank(holder);
        address[] memory callers = new address[](1);
        callers[0] = address(guard);
        bool[] memory perms = new bool[](1);
        perms[0] = true;
        ITokenboundPermissionsOrbio(account).setPermissions(callers, perms);
        guard.configure(account, SpinBotGuard.Limits(0.05 ether, 0.1 ether, uint64(block.timestamp + 400 days)));
        vm.stopPrank();
    }

    modifier forked() {
        if (address(guard) == address(0)) {
            emit log("skipped: set RPC_URL to run the fork tests");
            return;
        }
        _;
    }

    function _params(uint256 amountIn, uint256 usdgIn, uint256 minCreditOut, uint256 maxFills)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encode(OrbioAdapter.Params(amountIn, usdgIn, minCreditOut, maxFills));
    }

    function _trade(bytes memory params) internal returns (int256) {
        vm.prank(operator, operator);
        return guard.trade(SpinBotGuard.Trade(account, orbio, params, 0, 0, ""));
    }

    function _refused(bytes memory params, bytes4 err) internal {
        vm.prank(operator, operator);
        vm.expectRevert(err);
        guard.trade(SpinBotGuard.Trade(account, orbio, params, 0, 0, ""));
    }

    /// The beneficiary and the CREDIT burned of the one activation in the recorded logs.
    function _activation(Vm.Log[] memory logs) internal pure returns (address to, uint256 amount, uint256 seen) {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter != CREDIT || logs[i].topics[0] != ACTIVATED) continue;
            seen++;
            // Every field may be indexed or not: read the ones that are in the data from the end.
            bytes32 beneficiary;
            if (logs[i].topics.length == 4) {
                beneficiary = logs[i].topics[3];
                amount = abi.decode(logs[i].data, (uint256));
            } else if (logs[i].topics.length == 1) {
                (,, beneficiary, amount) = abi.decode(logs[i].data, (uint256, address, bytes32, uint256));
            } else {
                // activationId and from indexed.
                (beneficiary, amount) = abi.decode(logs[i].data, (bytes32, uint256));
            }
            to = address(uint160(uint256(beneficiary)));
        }
    }

    /// A quote: the USDG 0.01 ETH buys less 1%, and the CREDIT that buys less 1%.
    function _quoted(uint256 amountIn) internal returns (uint256 usdgIn, uint256 minCredit, uint256 maxFills) {
        maxFills = IOrbioExchange(EXCHANGE).MAX_FILLS();
        // The swap's output is read by doing it on a copy of the state, then going back.
        uint256 snapshot = vm.snapshotState();
        vm.deal(buyer, amountIn);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = abi.encode(address(2), amountIn);
        inputs[1] = abi.encode(
            buyer, amountIn, uint256(1), abi.encodePacked(orbio.weth(), USDG_FEE, USDG), false, new uint256[](0)
        );
        vm.prank(buyer, buyer);
        (bool ok,) = orbio.router().call{value: amountIn}(
            abi.encodeWithSignature("execute(bytes,bytes[],uint256)", hex"0b00", inputs, block.timestamp)
        );
        require(ok, "swap quote");
        uint256 out = IERC20(USDG).balanceOf(buyer);
        vm.revertToState(snapshot);
        usdgIn = (out * 99) / 100;
        (IOrbioQuote.Quote memory q,,) = IOrbioQuote(EXCHANGE).getActivationQuote(usdgIn, maxFills);
        minCredit = (q.creditOut * 99) / 100;
    }

    function test_a_top_up_activates_the_holders_balance_with_the_accounts_eth() public forked {
        (uint256 usdgIn, uint256 minCredit, uint256 maxFills) = _quoted(0.01 ether);
        assertGt(usdgIn, 0);
        uint256 ethBefore = account.balance;
        uint256 usdgBefore = IERC20(USDG).balanceOf(account);
        vm.recordLogs();
        int256 delta = _trade(_params(0.01 ether, usdgIn, minCredit, maxFills));
        (address to, uint256 burned, uint256 seen) = _activation(vm.getRecordedLogs());

        // The swap took what exactly `usdgIn` cost, under 0.01 ETH; the rest came back.
        assertLt(delta, 0);
        assertGt(delta, -0.01 ether);
        uint256 spent = uint256(-delta);
        assertEq(ethBefore - account.balance, spent + (spent * 50) / 10_000, "what it spent and the guard's fee on it");
        assertEq(seen, 1, "one activation");
        assertEq(to, holder, "activated to the Spinner's holder");
        assertGe(burned, minCredit);
        assertEq(IERC20(CREDIT).balanceOf(account), 0, "no CREDIT is left in the account");
        assertEq(IERC20(USDG).allowance(account, EXCHANGE), 0, "no approval is left");
        assertEq(IERC20(USDG).balanceOf(account), usdgBefore, "the swap gave exactly what the book took");
        emit log_named_decimal_uint("USDG to the book", usdgIn, 6);
        emit log_named_decimal_uint("CREDIT burned into the balance", burned, 6);
    }

    function test_the_swap_takes_only_the_eth_it_needs_and_usdg_held_before_is_not_spent() public forked {
        (uint256 usdgIn, uint256 minCredit, uint256 maxFills) = _quoted(0.01 ether);
        // 100 USDG of the holder's own in the account, and the router's wrapped ETH before.
        deal(USDG, account, 100e6);
        uint256 routerWeth = IERC20(orbio.weth()).balanceOf(orbio.router());
        uint256 ethBefore = account.balance;
        uint256 treasuryBefore = treasury.balance;
        // Room for the swap: 3% more ETH than it needs.
        _trade(_params(0.0103 ether, usdgIn, minCredit, maxFills));
        uint256 spent = ethBefore - account.balance;
        assertLt(spent, 0.0103 ether, "the ETH the swap did not use came back");
        assertGt(treasury.balance - treasuryBefore, 0, "the guard's fee");
        assertEq(treasury.balance - treasuryBefore, ((spent * 10_000) / 10_050) * 50 / 10_000, "on what was spent");
        assertGe(IERC20(USDG).balanceOf(account), 100e6, "the USDG held before is still there");
        assertEq(IERC20(orbio.weth()).balanceOf(orbio.router()), routerWeth, "no wrapped ETH is left in the router");
    }

    function test_a_spinner_held_by_another_spinners_account_tops_up_the_root_holder() public forked {
        // Spinner #2, in the holder's wallet; Spinner #1 moves into #2's account.
        vm.startPrank(holder);
        spinners.mint(1);
        address account2 = IRegistryCreateAccountOrbio(address(REGISTRY))
            .createAccount(ACCOUNT_V3, bytes32(0), block.chainid, address(spinners), 2);
        spinners.transferFrom(holder, account2, 1);
        vm.stopPrank();
        assertEq(spinners.ownerOf(1), account2);
        assertEq(orbio.beneficiaryOf(account), holder, "the root holder, not #2's account");
    }

    function test_a_holder_with_code_gets_no_balance_but_a_7702_wallet_does() public forked {
        // Spinner #1 to a contract: no balance can be made for it.
        OtherAccount vault = new OtherAccount();
        vm.prank(holder);
        spinners.transferFrom(holder, address(vault), 1);
        vm.expectRevert(OrbioAdapter.HolderIsContract.selector);
        orbio.beneficiaryOf(account);

        // Spinner #2 to a wallet with an EIP-7702 delegation: a wallet with a key.
        address delegated = makeAddr("delegated");
        vm.etch(delegated, abi.encodePacked(hex"ef0100", address(vault)));
        vm.startPrank(holder);
        spinners.mint(1);
        spinners.transferFrom(holder, delegated, 2);
        vm.stopPrank();
        address account2 = IRegistryCreateAccountOrbio(address(REGISTRY))
            .createAccount(ACCOUNT_V3, bytes32(0), block.chainid, address(spinners), 2);
        assertEq(orbio.beneficiaryOf(account2), delegated);
    }

    function test_the_balance_goes_to_whoever_holds_the_spinner_at_the_trade() public forked {
        address next = makeAddr("next holder");
        vm.prank(holder);
        spinners.transferFrom(holder, next, 1);
        assertEq(orbio.beneficiaryOf(account), next);
        // The new holder activates the Spinner and sets live trading for themselves (the guard's limits are per holder).
        vm.startPrank(next);
        spinners.activate(1);
        address[] memory callers = new address[](1);
        callers[0] = address(guard);
        bool[] memory perms = new bool[](1);
        perms[0] = true;
        ITokenboundPermissionsOrbio(account).setPermissions(callers, perms);
        guard.configure(account, SpinBotGuard.Limits(0.05 ether, 0.1 ether, uint64(block.timestamp + 30 days)));
        vm.stopPrank();
        (uint256 usdgIn, uint256 minCredit, uint256 maxFills) = _quoted(0.01 ether);
        vm.recordLogs();
        _trade(_params(0.01 ether, usdgIn, minCredit, maxFills));
        (address to,,) = _activation(vm.getRecordedLogs());
        assertEq(to, next);
    }

    function test_bounds_a_short_swap_or_book_and_the_holders_limits_refuse_a_top_up() public forked {
        (uint256 usdgIn, uint256 minCredit, uint256 maxFills) = _quoted(0.01 ether);
        uint256 max = IOrbioExchange(EXCHANGE).MAX_FILLS();
        _refused(_params(0, usdgIn, minCredit, maxFills), OrbioAdapter.ZeroAmount.selector);
        _refused(_params(0.01 ether, 0, minCredit, maxFills), OrbioAdapter.ZeroAmount.selector);
        _refused(_params(0.01 ether, usdgIn, 0, maxFills), OrbioAdapter.ZeroAmount.selector);
        _refused(_params(0.01 ether, usdgIn, minCredit, 0), OrbioAdapter.BadFills.selector);
        _refused(_params(0.01 ether, usdgIn, minCredit, max + 1), OrbioAdapter.BadFills.selector);

        // The swap gives less USDG than asked: the router refuses, and nothing changes.
        uint256 ethBefore = account.balance;
        vm.prank(operator, operator);
        vm.expectRevert();
        guard.trade(SpinBotGuard.Trade(account, orbio, _params(0.01 ether, usdgIn * 2, minCredit, maxFills), 0, 0, ""));
        // The book gives less CREDIT than asked.
        vm.prank(operator, operator);
        vm.expectRevert();
        guard.trade(SpinBotGuard.Trade(account, orbio, _params(0.01 ether, usdgIn, minCredit * 3, maxFills), 0, 0, ""));
        assertEq(account.balance, ethBefore);

        // Over the holder's limit per trade (0.05 ETH), with a top-up the book would take.
        (uint256 bigUsdg, uint256 bigCredit,) = _quoted(0.06 ether);
        _refused(_params(0.06 ether, bigUsdg, bigCredit, maxFills), SpinBotGuard.OverTradeLimit.selector);
    }

    function test_only_a_spinners_account_has_a_beneficiary_and_only_the_admin_withdraws() public forked {
        OtherAccount other = new OtherAccount();
        vm.expectRevert(OrbioAdapter.NotSpinner.selector);
        orbio.beneficiaryOf(address(other));
        vm.expectRevert(OrbioAdapter.NotSpinner.selector);
        orbio.plan(address(other), _params(1, 1, 1, 1));

        (IVenueAdapter.Call[] memory calls, IVenueAdapter.Route memory route) =
            orbio.plan(account, _params(0.01 ether, 1, 1, 1));
        assertEq(calls.length, 4);
        assertEq(route.token, address(0), "the guard counts no token");
        assertEq(calls[0].value, 0.01 ether);

        vm.deal(address(orbio), 1 ether);
        vm.expectRevert(OrbioAdapter.NotAdmin.selector);
        orbio.withdrawEth(1 ether);
        vm.prank(admin);
        vm.expectRevert(OrbioAdapter.NoTreasury.selector);
        orbio.withdrawEth(1 ether);
        vm.startPrank(admin);
        orbio.setTreasury(payable(treasury));
        orbio.withdrawEth(1 ether);
        vm.stopPrank();
        assertEq(treasury.balance, 1 ether);
    }

    function test_the_pool_must_exist() public forked {
        vm.expectRevert(OrbioAdapter.NoPool.selector);
        new OrbioAdapter(
            UniswapAdapter(payable(UNISWAP_ADAPTER)),
            IOrbioExchange(EXCHANGE),
            USDG,
            1234,
            IOrbioV3Factory(V3_FACTORY),
            address(spinners),
            IRootHolderRegistry(address(REGISTRY)),
            ACCOUNT_V3,
            admin
        );
    }
}
