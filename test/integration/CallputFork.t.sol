// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {SpinBotGuard} from "../../src/bots/SpinBotGuard.sol";
import {SpinBotGuardV2, IGuardState} from "../../src/bots/SpinBotGuardV2.sol";
import {AdminWithdrawable} from "../../src/utils/Withdrawable.sol";
import {IVenueAdapter} from "../../src/bots/IVenueAdapter.sol";
import {Routes} from "../../src/bots/Routes.sol";
import {UniswapAdapter} from "../../src/bots/adapters/UniswapAdapter.sol";
import {
    CallputAdapter,
    ICallputPositionManager,
    ICallputSettleManager,
    ICallputPriceFeed
} from "../../src/bots/adapters/CallputAdapter.sol";
import {CallputClaims} from "../../src/bots/adapters/CallputClaims.sol";
import {IERC20} from "../../src/interfaces/IERC20.sol";

interface ICallputTestRouter {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256);
}

interface ICallputTestAccount {
    function setPermissions(address[] calldata callers, bool[] calldata permissions) external;
}

interface IOptionBalances {
    function balanceOfBatch(address[] calldata accounts, uint256[] calldata ids)
        external
        view
        returns (uint256[] memory);
    function isApprovedForAll(address account, address operator) external view returns (bool);
}

interface IOwned {
    function owner() external view returns (address);
}

/**
 * CallputAdapter on a fork of Robinhood Chain, against Callput's own contracts, the deployed
 * guard and the deployed UniswapAdapter, with Spinner 11's account. Pinned just after the hand
 * test of 28 November 2026: the account had opened a BTC call spread (60,000 / 62,000, 4 December)
 * and sold a part of it, and Callput's keeper had paid that sale in a transaction of its own.
 *
 *   RPC_URL=<archive rpc> forge test --match-contract CallputFork -vv
 */
contract CallputFork is Test {
    SpinBotGuard constant GUARD = SpinBotGuard(payable(0xC82694a63cCf7b65d911d2Ad132159f8506d439b));
    UniswapAdapter constant UNISWAP = UniswapAdapter(payable(0x3A6FaD0d90088c92E4947Be2b5a8575d43bD9844));
    ICallputPositionManager constant POSITIONS = ICallputPositionManager(0x426a6b482893557E58cF38de635fEbB30Fd6a3C3);
    ICallputSettleManager constant SETTLE = ICallputSettleManager(0xd328D581f3Fb1Ca86D28D573bA1f17409e5112EF);
    address constant CONTROLLER = 0x0D240c1EbEeE7F74B40d6611326f5df98AB00e1B;
    IERC20 constant USDG = IERC20(0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168);
    address constant BTC_OPTIONS = 0x080084D6A1e9b6657EDc8DBa071BAa9D15Fcc500;
    uint16 constant BTC = 1;
    uint24 constant USDG_FEE = 100;

    /// Spinner 11's account, the option it holds, and its two requests of the hand test.
    address constant ACCOUNT = 0x3b4977f07F5565BA4fDB6cBE20B67197c6De8205;
    uint256 constant OPTION = 1769733722001815335804615104829680074324095604236627861602596333593559040;
    bytes32 constant OPEN_KEY = 0xf82047b18663da11c950edf567372ad5841895f7828a60c88d2b96a9fe6dea87;
    bytes32 constant CLOSE_KEY = 0x2079f1c8c5da7e90cfa5c9c2758f77e64e8f694616218fbe071d30a4eb2b7397;
    /// What Callput paid for the close: 2.318237 of the dollar token.
    uint256 constant CLOSE_PAID = 2_318_237;
    /// The BTC calls of 4 December at 60,000 and 62,000.
    bytes32 constant CALL_60K = 0x0001006b12730000000000ea6000000000000000000000000000000000000000;
    bytes32 constant CALL_62K = 0x0001006b12730000000000f23000000000000000000000000000000000000000;
    /// Some blocks after the keeper paid the close (the close was asked in block 124,876,110).
    uint256 constant PINNED_BLOCK = 124_876_500;
    /// Chainlink's ETH / USD and USDG / USD feeds on Robinhood Chain.
    ICallputPriceFeed constant ETH_USD = ICallputPriceFeed(0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9);
    ICallputPriceFeed constant USDG_USD = ICallputPriceFeed(0x61B7e5650328764B076A108EFF5fa7282a1B9aD2);
    address constant SWAP_ROUTER = 0xCaf681a66D020601342297493863E78C959E5cb2;
    address constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;

    bytes32 constant REQUEST_KEY = keccak256("GenerateRequestKey(address,bytes32,bool)");

    bool forked;
    CallputAdapter adapter;
    CallputClaims claims;
    bytes32 route;
    address operator = makeAddr("operator");
    address holder;

    function setUp() public {
        string memory rpc = vm.envOr("RPC_URL", string(""));
        if (bytes(rpc).length == 0) return; // every test below skips
        vm.createSelectFork(rpc, PINNED_BLOCK);
        forked = true;

        route = Routes.uniswap(false, USDG_FEE, 0, address(0), address(0), 0, 0, address(0));
        claims = new CallputClaims();
        adapter = new CallputAdapter(POSITIONS, SETTLE, CONTROLLER, address(USDG), claims, UNISWAP, route, USDG_FEE, ETH_USD, USDG_USD, 200, 25 hours);
        adapter.setAsset(BTC, BTC_OPTIONS);

        address admin = GUARD.admin();
        vm.startPrank(admin);
        GUARD.addVenue(address(adapter));
        GUARD.setOperator(operator, true);
        vm.stopPrank();

        holder = IOwned(ACCOUNT).owner();
        vm.prank(holder);
        GUARD.configure(ACCOUNT, SpinBotGuard.Limits(1 ether, 5 ether, uint64(block.timestamp + 1 days)));
        vm.deal(ACCOUNT, 1 ether);
    }

    function _params() internal pure returns (CallputAdapter.Params memory p) {}

    function _path() internal pure returns (address[] memory path) {
        path = new address[](1);
        path[0] = address(USDG);
    }

    function _trade(CallputAdapter.Params memory p) internal returns (int256) {
        vm.prank(operator);
        return GUARD.trade(ACCOUNT, adapter, abi.encode(p));
    }

    function _held() internal view returns (uint256) {
        address[] memory accounts = new address[](1);
        uint256[] memory ids = new uint256[](1);
        accounts[0] = ACCOUNT;
        ids[0] = OPTION;
        return IOptionBalances(BTC_OPTIONS).balanceOfBatch(accounts, ids)[0];
    }

    /// The key of the request a trade made.
    function _key(Vm.Log[] memory logs) internal pure returns (bytes32 key) {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(POSITIONS) && logs[i].topics[0] == REQUEST_KEY) key = logs[i].topics[2];
        }
    }

    function test_fork_home_sells_what_callput_paid_for_a_close_once() public {
        if (!forked) return;
        uint256 usdgBefore = USDG.balanceOf(ACCOUNT);
        assertGe(usdgBefore, CLOSE_PAID, "the keeper's payment is in the account");
        uint256 ethBefore = ACCOUNT.balance;
        uint256 treasuryBefore = GUARD.treasury().balance;

        CallputAdapter.Params memory p = _params();
        p.action = CallputAdapter.Action.Home;
        p.key = CLOSE_KEY;
        p.minEthOut = 1;
        int256 delta = _trade(p);

        // Exactly the request's amount left, and nothing else of the account's dollar token.
        assertEq(usdgBefore - USDG.balanceOf(ACCOUNT), CLOSE_PAID);
        assertGt(delta, 0, "ETH came home");
        // 2.3 dollars of ETH, at any ETH price between 500 and 10,000 dollars.
        assertGt(uint256(delta), 0.00023 ether);
        assertLt(uint256(delta), 0.0047 ether);
        // The guard took its fee from what arrived.
        assertEq(GUARD.treasury().balance - treasuryBefore, (uint256(delta) * GUARD.feeBps()) / 10_000);
        assertGt(ACCOUNT.balance + 0.001 ether, ethBefore, "more ETH than before, but for the gas refund");
        assertEq(USDG.allowance(ACCOUNT, UNISWAP.permit2()), 0, "no approval left");
        assertTrue(claims.marked(ACCOUNT, adapter.claimId(CLOSE_KEY, false)));

        // The same request a second time: refused, and no more of the dollar token leaves.
        vm.prank(operator);
        vm.expectRevert();
        GUARD.trade(ACCOUNT, adapter, abi.encode(p));
        assertEq(usdgBefore - USDG.balanceOf(ACCOUNT), CLOSE_PAID);
    }

    function test_fork_home_is_only_for_a_request_callput_paid_this_account() public {
        if (!forked) return;
        CallputAdapter.Params memory p = _params();
        p.action = CallputAdapter.Action.Home;
        p.minEthOut = 1;

        // The open of the hand test was filled, not cancelled: nothing came back for it.
        p.key = OPEN_KEY;
        p.open = true;
        vm.expectRevert(CallputAdapter.NotPaid.selector);
        adapter.plan(ACCOUNT, abi.encode(p));

        // A close key read as an open, and a key that is no request.
        p.key = CLOSE_KEY;
        vm.expectRevert(CallputAdapter.NotPaid.selector);
        adapter.plan(ACCOUNT, abi.encode(p));
        p.open = false;
        p.key = keccak256("no such request");
        vm.expectRevert(CallputAdapter.NotPaid.selector);
        adapter.plan(ACCOUNT, abi.encode(p));

        // Another account cannot sell on this account's request.
        p.key = CLOSE_KEY;
        vm.expectRevert(CallputAdapter.NotTheAccounts.selector);
        adapter.plan(address(0xBEEF), abi.encode(p));

        // A sale needs a least amount.
        p.minEthOut = 0;
        vm.expectRevert(CallputAdapter.ZeroAmount.selector);
        adapter.plan(ACCOUNT, abi.encode(p));
    }

    function test_fork_home_reads_a_cancelled_open_as_what_callput_gave_back() public {
        if (!forked) return;
        // A request of another trader that Callput's keeper cancelled (block 121,643,447): it gave
        // back the request's 1.000000 of the dollar token in that transaction.
        address trader = 0xA954D6aF83433B1cFEFf295A75C8b2a418Cc3A2d;
        bytes32 key = 0x9b0c5a53db14880389405ce88c5de506610223f41ad972a653bfbf1ef0c23216;
        (address owner,,,,, uint256 amountIn,, bool inNAT,, uint8 status,,,) = POSITIONS.openPositionRequests(key);
        assertEq(owner, trader);
        assertEq(amountIn, 1_000_000);
        assertFalse(inNAT);
        assertEq(status, 1, "cancelled");

        CallputAdapter.Params memory p = _params();
        p.action = CallputAdapter.Action.Home;
        p.key = key;
        p.open = true;
        p.minEthOut = 1;
        (IVenueAdapter.Call[] memory calls, IVenueAdapter.Route memory r) = adapter.plan(trader, abi.encode(p));
        // The mark first, then the sale UniswapAdapter plans for exactly that amount.
        assertEq(calls[0].target, address(claims));
        assertEq(calls[0].data, abi.encodeCall(CallputClaims.mark, (adapter.claimId(key, true))));
        assertEq(calls[1].target, address(USDG));
        assertEq(calls[1].data, abi.encodeWithSignature("approve(address,uint256)", UNISWAP.permit2(), 1_000_000));
        assertEq(r.token, address(0), "the guard counts no token for it");

        // The same key read as a close, and the request as another account's.
        p.open = false;
        vm.expectRevert(CallputAdapter.NotPaid.selector);
        adapter.plan(trader, abi.encode(p));
        p.open = true;
        vm.expectRevert(CallputAdapter.NotTheAccounts.selector);
        adapter.plan(ACCOUNT, abi.encode(p));
    }

    function test_fork_home_through_the_guard_for_a_cancelled_open() public {
        if (!forked) return;
        // No request of this account was cancelled on chain: the position manager's answers for one
        // key are set here as it gives them for a cancelled open of 2.000000.
        bytes32 key = keccak256("a cancelled open");
        address[] memory path = new address[](1);
        path[0] = address(USDG);
        vm.mockCall(
            address(POSITIONS),
            abi.encodeCall(ICallputPositionManager.openPositionRequests, (key)),
            abi.encode(
                ACCOUNT,
                BTC,
                uint40(0),
                uint256(0),
                uint256(1),
                uint256(2e6),
                uint256(0),
                false,
                uint40(0),
                uint8(1),
                uint256(0),
                uint256(0),
                uint40(0)
            )
        );
        vm.mockCall(
            address(POSITIONS),
            abi.encodeCall(ICallputPositionManager.getOpenPositionRequestPath, (key)),
            abi.encode(path)
        );
        uint256 usdgBefore = USDG.balanceOf(ACCOUNT);
        CallputAdapter.Params memory p = _params();
        p.action = CallputAdapter.Action.Home;
        p.key = key;
        p.open = true;
        p.minEthOut = 1;
        int256 delta = _trade(p);
        assertEq(usdgBefore - USDG.balanceOf(ACCOUNT), 2e6);
        assertGt(delta, 0);
        vm.prank(operator);
        vm.expectRevert();
        GUARD.trade(ACCOUNT, adapter, abi.encode(p));
    }

    function test_fork_home_is_only_for_a_request_in_the_dollar_token() public {
        if (!forked) return;
        CallputAdapter.Params memory p = _params();
        p.action = CallputAdapter.Action.Home;
        p.key = CLOSE_KEY;
        p.minEthOut = 1;
        // The hand test's close names the dollar token alone: it plans.
        adapter.plan(ACCOUNT, abi.encode(p));

        // The same request with a path that ends in another token, or a swap on the way: its amount is not of the dollar token.
        address weth = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
        address[] memory other = new address[](1);
        other[0] = weth;
        bytes memory pathCall = abi.encodeCall(ICallputPositionManager.getClosePositionRequestPath, (CLOSE_KEY));
        vm.mockCall(address(POSITIONS), pathCall, abi.encode(other));
        vm.expectRevert(CallputAdapter.NotTheToken.selector);
        adapter.plan(ACCOUNT, abi.encode(p));
        address[] memory two = new address[](2);
        two[0] = weth;
        two[1] = address(USDG);
        vm.mockCall(address(POSITIONS), pathCall, abi.encode(two));
        vm.expectRevert(CallputAdapter.NotTheToken.selector);
        adapter.plan(ACCOUNT, abi.encode(p));
        vm.clearMockedCalls();

        // A cancelled open that was paid in ETH: its amount is in wei.
        bytes32 key = keccak256("an open paid in ETH");
        address[] memory usdg = new address[](1);
        usdg[0] = address(USDG);
        vm.mockCall(
            address(POSITIONS),
            abi.encodeCall(ICallputPositionManager.openPositionRequests, (key)),
            abi.encode(
                ACCOUNT,
                BTC,
                uint40(0),
                uint256(0),
                uint256(1),
                uint256(2e6),
                uint256(0),
                true,
                uint40(0),
                uint8(1),
                uint256(0),
                uint256(0),
                uint40(0)
            )
        );
        vm.mockCall(
            address(POSITIONS),
            abi.encodeCall(ICallputPositionManager.getOpenPositionRequestPath, (key)),
            abi.encode(usdg)
        );
        p.key = key;
        p.open = true;
        vm.expectRevert(CallputAdapter.NotTheToken.selector);
        adapter.plan(ACCOUNT, abi.encode(p));
    }

    function test_fork_close_asks_callput_to_sell_a_part() public {
        if (!forked) return;
        uint256 held = _held();
        assertEq(held, 329_071, "0.00329071 BTC of the spread, after the hand test's sale");
        uint256 usdgBefore = USDG.balanceOf(ACCOUNT);

        CallputAdapter.Params memory p = _params();
        p.action = CallputAdapter.Action.Close;
        p.asset = BTC;
        p.optionTokenId = OPTION;
        p.size = 100_000;
        p.minAmountOut = 1;
        vm.recordLogs();
        int256 delta = _trade(p);
        bytes32 key = _key(vm.getRecordedLogs());
        assertTrue(key != bytes32(0), "a request was made");

        // Callput holds the part until its keeper acts; the request is the account's, and pending.
        assertEq(held - _held(), 100_000);
        (address owner,,, uint256 optionTokenId, uint256 size,,, bool withdrawNAT,, uint8 status,,,) =
            POSITIONS.closePositionRequests(key);
        assertEq(owner, ACCOUNT);
        assertEq(optionTokenId, OPTION);
        assertEq(size, 100_000);
        assertFalse(withdrawNAT);
        assertEq(status, 0, "pending");
        // Only the request fee left the account, and the permission is taken back.
        assertEq(uint256(-delta), POSITIONS.executionFee());
        assertEq(USDG.balanceOf(ACCOUNT), usdgBefore);
        assertFalse(IOptionBalances(BTC_OPTIONS).isApprovedForAll(ACCOUNT, CONTROLLER));

        // What is not paid yet cannot be sold.
        CallputAdapter.Params memory home = _params();
        home.action = CallputAdapter.Action.Home;
        home.key = key;
        home.minEthOut = 1;
        vm.expectRevert(CallputAdapter.NotPaid.selector);
        adapter.plan(ACCOUNT, abi.encode(home));
    }

    function test_fork_open_pays_with_the_dollar_token_the_bot_bought() public {
        if (!forked) return;
        // The bot buys the dollar token through the guard, as it does for a perps margin: 0.004 ETH of it.
        UniswapAdapter.Params memory buy = UniswapAdapter.Params({
            v4: false,
            buy: true,
            token: address(USDG),
            fee: USDG_FEE,
            tickSpacing: 0,
            hooks: address(0),
            via: address(0),
            viaFee: 0,
            viaTickSpacing: 0,
            viaHooks: address(0),
            amountIn: 0.004 ether,
            minOut: 1
        });
        uint256 usdgBefore = USDG.balanceOf(ACCOUNT);
        vm.prank(operator);
        GUARD.trade(ACCOUNT, UNISWAP, abi.encode(buy));
        uint256 bought = USDG.balanceOf(ACCOUNT) - usdgBefore;
        assertGt(bought, 2e6, "some dollars");
        assertEq(GUARD.credit(ACCOUNT, address(USDG), route), bought);

        CallputAdapter.Params memory p = _params();
        p.action = CallputAdapter.Action.Open;
        p.asset = BTC;
        p.longId = CALL_60K;
        p.shortId = CALL_62K;
        p.isCall = true;
        p.amountIn = bought;
        p.minSize = 1;
        vm.recordLogs();
        int256 delta = _trade(p);
        bytes32 key = _key(vm.getRecordedLogs());
        assertTrue(key != bytes32(0), "a request was made");

        // Callput took the dollar token; the guard took it from the route's credit.
        assertEq(USDG.balanceOf(ACCOUNT), usdgBefore);
        assertEq(GUARD.credit(ACCOUNT, address(USDG), route), 0);
        assertEq(USDG.allowance(ACCOUNT, CONTROLLER), 0, "no approval left");
        assertEq(uint256(-delta), POSITIONS.executionFee());
        (address owner, uint16 asset,,, uint256 minSize, uint256 amountIn,, bool inNAT,, uint8 status,,,) =
            POSITIONS.openPositionRequests(key);
        assertEq(owner, ACCOUNT);
        assertEq(asset, BTC);
        assertEq(minSize, 1);
        assertEq(amountIn, bought);
        assertFalse(inNAT);
        assertEq(status, 0, "pending");

        // The dollar token the keeper paid earlier has no credit: an open cannot spend it.
        p.amountIn = CLOSE_PAID;
        vm.prank(operator);
        vm.expectRevert(SpinBotGuard.NoCredit.selector);
        GUARD.trade(ACCOUNT, adapter, abi.encode(p));
    }

    function test_fork_an_open_is_a_spread_bought_on_a_listed_asset() public {
        if (!forked) return;
        CallputAdapter.Params memory p = _params();
        p.action = CallputAdapter.Action.Open;
        p.asset = BTC;
        p.longId = CALL_60K;
        p.shortId = CALL_62K;
        p.isCall = true;
        p.amountIn = 5e6;
        p.minSize = 1;
        (IVenueAdapter.Call[] memory calls, IVenueAdapter.Route memory r) = adapter.plan(ACCOUNT, abi.encode(p));
        assertEq(calls.length, 3);
        assertEq(calls[1].value, POSITIONS.executionFee());
        assertEq(r.token, address(USDG));
        assertEq(r.id, route);

        // A call spread bought holds the lower strike; a put spread, the higher.
        (p.longId, p.shortId) = (CALL_62K, CALL_60K);
        vm.expectRevert(CallputAdapter.NotASpread.selector);
        adapter.plan(ACCOUNT, abi.encode(p));
        p.isCall = false;
        adapter.plan(ACCOUNT, abi.encode(p));
        (p.longId, p.shortId) = (CALL_60K, CALL_60K);
        vm.expectRevert(CallputAdapter.NotASpread.selector);
        adapter.plan(ACCOUNT, abi.encode(p));

        // An id with anything after its strike.
        p.isCall = true;
        p.longId = CALL_60K;
        p.shortId = bytes32(uint256(CALL_62K) | 1);
        vm.expectRevert(CallputAdapter.NotASpread.selector);
        adapter.plan(ACCOUNT, abi.encode(p));
        p.shortId = CALL_62K;
        p.longId = bytes32(uint256(CALL_60K) | (1 << 151));
        vm.expectRevert(CallputAdapter.NotASpread.selector);
        adapter.plan(ACCOUNT, abi.encode(p));

        // Two expiries, or another asset's options.
        p.isCall = true;
        p.longId = CALL_60K;
        p.shortId = 0x0001006b246b0000000000f23000000000000000000000000000000000000000;
        vm.expectRevert(CallputAdapter.NotASpread.selector);
        adapter.plan(ACCOUNT, abi.encode(p));
        p.shortId = CALL_62K;
        p.asset = 2;
        vm.expectRevert(CallputAdapter.UnknownAsset.selector);
        adapter.plan(ACCOUNT, abi.encode(p));
        adapter.setAsset(2, address(0xE7));
        vm.expectRevert(CallputAdapter.NotASpread.selector);
        adapter.plan(ACCOUNT, abi.encode(p));

        // No least size, or nothing paid.
        p.asset = BTC;
        p.minSize = 0;
        vm.expectRevert(CallputAdapter.ZeroAmount.selector);
        adapter.plan(ACCOUNT, abi.encode(p));
        p.minSize = 1;
        p.amountIn = 0;
        vm.expectRevert(CallputAdapter.ZeroAmount.selector);
        adapter.plan(ACCOUNT, abi.encode(p));
    }

    function test_fork_a_settle_brings_the_dollar_token_in_on_the_route() public {
        if (!forked) return;
        CallputAdapter.Params memory p = _params();
        p.action = CallputAdapter.Action.Settle;
        p.asset = BTC;
        p.optionTokenId = OPTION;
        (IVenueAdapter.Call[] memory calls, IVenueAdapter.Route memory r) = adapter.plan(ACCOUNT, abi.encode(p));
        assertEq(calls.length, 3);
        assertEq(calls[0].target, BTC_OPTIONS);
        assertEq(calls[1].target, address(SETTLE));
        assertEq(calls[1].value, 0);
        assertEq(
            calls[1].data,
            abi.encodeWithSelector(bytes4(0xbe6efe00), _path(), BTC, OPTION, uint256(0), false),
            "the call Callput's settlements on chain make"
        );
        assertEq(calls[2].target, BTC_OPTIONS);
        // The guard credits what arrives to the route the bot sells the dollar token through.
        assertEq(r.token, address(USDG));
        assertEq(r.id, route);
        assertFalse(r.open);

        // An option token of another asset than the one named.
        p.asset = 2;
        adapter.setAsset(2, address(0xE7));
        vm.expectRevert(CallputAdapter.UnknownAsset.selector);
        adapter.plan(ACCOUNT, abi.encode(p));
    }

    // ── Home: the floor, and what it sells ──────────────────────────────

    /// The position manager's answers for `key`, as it gives them for a cancelled open that gave back `amount`.
    function _cancelledOpen(bytes32 key, uint256 amount) internal returns (CallputAdapter.Params memory p) {
        vm.mockCall(
            address(POSITIONS),
            abi.encodeCall(ICallputPositionManager.openPositionRequests, (key)),
            abi.encode(ACCOUNT, BTC, uint40(0), uint256(0), uint256(1), amount, uint256(0), false, uint40(0), uint8(1), uint256(0), uint256(0), uint40(0))
        );
        vm.mockCall(address(POSITIONS), abi.encodeCall(ICallputPositionManager.getOpenPositionRequestPath, (key)), abi.encode(_path()));
        p.action = CallputAdapter.Action.Home;
        p.key = key;
        p.open = true;
        p.minEthOut = 1;
    }

    /// Someone buys WETH with `usdg` in the dollar token's pool: the dollar token is worth less ETH there.
    function _pushThePool(uint256 usdg) internal {
        address pusher = makeAddr("pusher");
        deal(address(USDG), pusher, usdg);
        vm.startPrank(pusher);
        USDG.approve(SWAP_ROUTER, usdg);
        ICallputTestRouter(SWAP_ROUTER).exactInputSingle(
            ICallputTestRouter.ExactInputSingleParams(address(USDG), WETH, USDG_FEE, pusher, usdg, 0, 0)
        );
        vm.stopPrank();
    }

    function test_fork_home_sells_for_no_less_than_the_feeds_price_whatever_the_operator_asks() public {
        if (!forked) return;
        CallputAdapter.Params memory p = _cancelledOpen(keccak256("a cancelled open"), 200e6);
        deal(address(USDG), ACCOUNT, USDG.balanceOf(ACCOUNT) + 200e6);
        uint256 floor = adapter.homeFloor(200e6);
        assertGt(floor, 0);
        emit log_named_uint("the floor for 200 USDG (wei)", floor);

        // At the market's own price the sale passes the floor.
        uint256 snapshot = vm.snapshotState();
        int256 fair = _trade(p);
        assertGe(uint256(fair), floor);
        vm.revertToState(snapshot);

        // The pool is pushed, and the operator asks for at least 1 wei: the sale is refused.
        _pushThePool(400_000e6);
        vm.prank(operator);
        vm.expectRevert();
        GUARD.trade(ACCOUNT, adapter, abi.encode(p));

        // What it would have paid, with the floor off (the admin's switch): less than the floor.
        adapter.setHomeFloor(10_000, 0);
        assertEq(adapter.homeFloor(200e6), 0);
        int256 pushed = _trade(p);
        assertLt(uint256(pushed), floor, "the floor is what refused it");
        emit log_named_uint("at the market's price (wei)", uint256(fair));
        emit log_named_uint("in the pushed pool (wei)", uint256(pushed));
    }

    function test_fork_an_operators_higher_minimum_still_holds() public {
        if (!forked) return;
        CallputAdapter.Params memory p = _cancelledOpen(keccak256("a cancelled open"), 200e6);
        deal(address(USDG), ACCOUNT, USDG.balanceOf(ACCOUNT) + 200e6);
        p.minEthOut = adapter.homeFloor(200e6) * 2;
        vm.prank(operator);
        vm.expectRevert();
        GUARD.trade(ACCOUNT, adapter, abi.encode(p));
    }

    function test_fork_an_old_feed_answer_stops_the_sale_until_the_admin_says_otherwise() public {
        if (!forked) return;
        CallputAdapter.Params memory p = _cancelledOpen(keccak256("a cancelled open"), 2e6);
        vm.warp(block.timestamp + 26 hours);
        vm.expectRevert(CallputAdapter.StaleFeed.selector);
        adapter.plan(ACCOUNT, abi.encode(p));
        vm.expectRevert(CallputAdapter.StaleFeed.selector);
        adapter.homeFloor(2e6);
        // A longer age, or no floor: the admin's to set.
        adapter.setHomeFloor(200, 30 days);
        adapter.plan(ACCOUNT, abi.encode(p));
        vm.warp(block.timestamp + 60 days);
        vm.expectRevert(CallputAdapter.StaleFeed.selector);
        adapter.plan(ACCOUNT, abi.encode(p));
        adapter.setHomeFloor(10_000, 0);
        adapter.plan(ACCOUNT, abi.encode(p));
    }

    function test_only_the_admin_sets_the_floor_up_to_the_whole() public {
        if (!forked) return;
        vm.prank(operator);
        vm.expectRevert(AdminWithdrawable.NotAdmin.selector);
        adapter.setHomeFloor(1, 1);
        vm.expectRevert(CallputAdapter.SlippageOverAll.selector);
        adapter.setHomeFloor(10_001, 1);
        adapter.setHomeFloor(0, type(uint32).max);
        assertEq(adapter.maxSlippageBps(), 0);
        assertEq(adapter.maxFeedAge(), type(uint32).max);
        adapter.setHomeFloor(10_000, 0);
    }

    function test_fork_home_sells_only_a_payout_the_account_still_holds() public {
        if (!forked) return;
        CallputAdapter.Params memory p = _cancelledOpen(keccak256("a cancelled open"), 2e6);
        // The account holds the dollar token the bot bought and no more: the holder moved the payout out.
        uint256 credit = GUARD.credit(ACCOUNT, address(USDG), route);
        deal(address(USDG), ACCOUNT, credit + 2e6 - 1);
        vm.prank(operator);
        vm.expectRevert(CallputAdapter.PayoutNotHeld.selector);
        GUARD.trade(ACCOUNT, adapter, abi.encode(p));
        assertEq(USDG.balanceOf(ACCOUNT), credit + 2e6 - 1, "none of the bot's dollar token was sold in its place");
        assertFalse(claims.marked(ACCOUNT, adapter.claimId(p.key, true)), "and the request is not used up");
        // With the payout in the account, it is sold, and the credit is as it was.
        deal(address(USDG), ACCOUNT, credit + 2e6);
        _trade(p);
        assertEq(USDG.balanceOf(ACCOUNT), credit);
        assertEq(GUARD.credit(ACCOUNT, address(USDG), route), credit);
    }

    // ── A close's own charge ────────────────────────────────────────────

    function test_fork_only_a_close_names_a_charge_and_it_is_callputs_request_fee() public {
        if (!forked) return;
        CallputAdapter.Params memory p = _params();
        p.asset = BTC;
        p.optionTokenId = OPTION;
        p.action = CallputAdapter.Action.Close;
        assertEq(adapter.exitCost(ACCOUNT, abi.encode(p)), POSITIONS.executionFee());
        assertGt(POSITIONS.executionFee(), 0);
        p.action = CallputAdapter.Action.Open;
        assertEq(adapter.exitCost(ACCOUNT, abi.encode(p)), 0);
        p.action = CallputAdapter.Action.Settle;
        assertEq(adapter.exitCost(ACCOUNT, abi.encode(p)), 0);
        p.action = CallputAdapter.Action.Home;
        assertEq(adapter.exitCost(ACCOUNT, abi.encode(p)), 0);
    }

    function test_fork_with_zero_limits_the_bot_still_closes_through_the_new_guard_and_the_deployed_one_does_not() public {
        if (!forked) return;
        CallputAdapter.Params memory p = _params();
        p.action = CallputAdapter.Action.Close;
        p.asset = BTC;
        p.optionTokenId = OPTION;
        p.size = 100_000;
        p.minAmountOut = 1;
        address holder = IOwned(ACCOUNT).owner();
        vm.prank(holder);
        GUARD.configure(ACCOUNT, SpinBotGuard.Limits(0, 0, uint64(block.timestamp + 1 days)));
        vm.prank(operator);
        vm.expectRevert(SpinBotGuard.NotEnabled.selector);
        GUARD.trade(ACCOUNT, adapter, abi.encode(p));

        // The new guard, with the deployed one before it: the holder moves, the limits (zero) come with the account.
        SpinBotGuardV2 next = new SpinBotGuardV2(
            GUARD.registry(), GUARD.accountImplementation(), GUARD.collection(), address(this), GUARD.treasury(), GUARD.feeBps(), 1 gwei, 0.001 ether, 85_000, 80_000, IGuardState(address(GUARD))
        );
        next.setOperator(operator, true);
        next.addVenue(address(adapter));
        address[] memory callers = new address[](2);
        callers[0] = address(next);
        callers[1] = address(GUARD);
        bool[] memory perms = new bool[](2);
        perms[0] = true;
        vm.prank(holder);
        ICallputTestAccount(ACCOUNT).setPermissions(callers, perms);
        uint256 held = _held();
        vm.prank(operator);
        next.trade(SpinBotGuardV2.Trade(ACCOUNT, adapter, abi.encode(p), 0, 0, ""));
        assertEq(held - _held(), 100_000, "the close was asked for");
        // An open is still refused: the limits are zero.
        CallputAdapter.Params memory open = _params();
        open.asset = BTC;
        open.longId = CALL_60K;
        open.shortId = CALL_62K;
        open.isCall = true;
        open.amountIn = 1e6;
        open.minSize = 1;
        vm.prank(operator);
        vm.expectRevert(SpinBotGuardV2.NotEnabled.selector);
        next.trade(SpinBotGuardV2.Trade(ACCOUNT, adapter, abi.encode(open), 0, 0, ""));
    }

    function test_only_the_admin_sets_the_route_the_fee_and_the_assets() public {
        CallputClaims c = new CallputClaims();
        CallputAdapter a = new CallputAdapter(POSITIONS, SETTLE, CONTROLLER, address(USDG), c, UNISWAP, bytes32(0), 100, ETH_USD, USDG_USD, 200, 25 hours);
        a.setRoute(bytes32(uint256(7)));
        a.setSwapFee(500);
        a.setAsset(3, address(0xA3));
        assertEq(a.route(), bytes32(uint256(7)));
        assertEq(a.swapFee(), 500);
        assertEq(a.optionToken(3), address(0xA3));
        vm.startPrank(address(0xBAD));
        vm.expectRevert();
        a.setRoute(bytes32(0));
        vm.expectRevert();
        a.setSwapFee(1);
        vm.expectRevert();
        a.setAsset(3, address(0));
        vm.stopPrank();
    }

    function test_a_mark_is_once_for_an_account_and_an_id() public {
        CallputClaims c = new CallputClaims();
        bytes32 id = keccak256("request");
        vm.prank(address(0xA1));
        c.mark(id);
        assertTrue(c.marked(address(0xA1), id));
        vm.prank(address(0xA1));
        vm.expectRevert(CallputClaims.AlreadyMarked.selector);
        c.mark(id);
        // Another account's mark of the same id is its own.
        vm.prank(address(0xA2));
        c.mark(id);
        assertTrue(c.marked(address(0xA2), id));
    }
}
