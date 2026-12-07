// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {SpinBotGuard, IERC6551Registry, IERC6551Executable} from "../../src/bots/SpinBotGuard.sol";
import {SpinBotGuardV2, IGuardState} from "../../src/bots/SpinBotGuardV2.sol";
import {IVenueExit} from "../../src/bots/IVenueExit.sol";
import {IVenueAdapter} from "../../src/bots/IVenueAdapter.sol";
import {MockSpinners, ThiefAdapter, ITokenboundV3, IRegistryCreate} from "./SpinBotGuard.t.sol";

interface ITokenboundOverrides {
    function setOverrides(bytes4[] calldata selectors, address[] calldata implementations) external;
}

/// Code an account can run when it receives ETH: it does nothing.
contract Quiet {
    fallback() external payable {}
}

/// A token only its market mints and burns; holders move it.
contract Coin {
    address immutable market = msg.sender;
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        require(msg.sender == market);
        balanceOf[to] += amount;
    }

    function burn(address from, uint256 amount) external {
        require(msg.sender == market);
        balanceOf[from] -= amount;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// A market for one coin at 1,000 coins an ETH, with the ways a trade's ETH can come back.
contract Market {
    Coin public immutable coin = new Coin();

    receive() external payable {}

    function buy(address to) external payable {
        coin.mint(to, msg.value * 1000);
    }

    /// A buy that takes `keep` of the ETH sent and sends the rest back.
    function buyKeeping(address to, uint256 keep) external payable {
        coin.mint(to, keep * 1000);
        (bool ok,) = msg.sender.call{value: msg.value - keep}("");
        require(ok);
    }

    /// A buy during which `extra` more ETH reaches the buyer, as money it was owed elsewhere would.
    function buyWithInflow(address to, uint256 extra) external payable {
        coin.mint(to, msg.value * 1000);
        (bool ok,) = msg.sender.call{value: extra}("");
        require(ok);
    }

    function sell(uint256 amount) external {
        coin.burn(msg.sender, amount);
        (bool ok,) = msg.sender.call{value: amount / 1000}("");
        require(ok);
    }

    /// A close that asks ETH for itself and pays nothing now.
    function close() external payable {}
}

/// A venue of the market: each trade names its route. It says what a close may cost (`IVenueExit`).
contract RouteVenue is IVenueAdapter, IVenueExit {
    enum Kind {
        Buy,
        Sell,
        BuyKeeping,
        BuyWithInflow,
        Close
    }

    struct P {
        Kind kind;
        uint256 amount;
        uint256 extra;
        bytes32 route;
        bool open;
    }

    Market public immutable market = new Market();
    uint256 public closeCharge = 0.001 ether;

    function plan(address account, bytes calldata params) external view returns (Call[] memory calls, Route memory route) {
        P memory p = abi.decode(params, (P));
        calls = new Call[](1);
        route = Route(address(market.coin()), p.route, p.open);
        if (p.kind == Kind.Buy) calls[0] = Call(address(market), p.amount, abi.encodeCall(Market.buy, (account)));
        else if (p.kind == Kind.Sell) calls[0] = Call(address(market), 0, abi.encodeCall(Market.sell, (p.amount)));
        else if (p.kind == Kind.BuyKeeping) calls[0] = Call(address(market), p.amount, abi.encodeCall(Market.buyKeeping, (account, p.extra)));
        else if (p.kind == Kind.BuyWithInflow) calls[0] = Call(address(market), p.amount, abi.encodeCall(Market.buyWithInflow, (account, p.extra)));
        else {
            calls[0] = Call(address(market), p.amount, abi.encodeCall(Market.close, ()));
            route = Route(address(0), bytes32(0), false);
        }
    }

    function exitCost(address, bytes calldata params) external view returns (uint256) {
        return abi.decode(params, (P)).kind == Kind.Close ? closeCharge : 0;
    }
}

/**
 * SpinBotGuardV2 where it differs from SpinBotGuard, and an account's move from one to the other.
 * On a fork of Robinhood Chain, against the deployed ERC-6551 registry and Tokenbound AccountV3.
 * (test/integration/SpinBotGuardV2Parity.t.sol holds it to SpinBotGuard's own tests.)
 */
contract SpinBotGuardV2Fork is Test {
    IERC6551Registry constant REGISTRY = IERC6551Registry(0x000000006551c19487814612e58FE06813775758);
    address constant ACCOUNT_V3 = 0x41C8f39463A868d3A88af00cd0fe7102F30E44eC;
    uint256 constant PINNED_BLOCK = 84_174_500;
    bytes32 constant A = keccak256("route a");
    bytes32 constant B = keccak256("route b");

    SpinBotGuard old;
    SpinBotGuardV2 guard;
    RouteVenue venue;
    Coin coin;
    MockSpinners spinners;
    address account;
    address admin = makeAddr("admin");
    address treasury = makeAddr("treasury");
    address operator = makeAddr("operator");
    address holder = makeAddr("holder");
    address buyer = makeAddr("buyer");
    address stranger = makeAddr("stranger");
    address guardian = makeAddr("guardian");
    address cosigner;
    uint256 cosignerKey;

    function setUp() public {
        string memory rpc = vm.envOr("RPC_URL", string(""));
        if (bytes(rpc).length == 0) return; // every test below skips
        vm.createSelectFork(rpc, PINNED_BLOCK);
        vm.etch(0x000000000000000000000000000000000000006C, "");
        (cosigner, cosignerKey) = makeAddrAndKey("cosigner");

        spinners = new MockSpinners();
        account = _mint(holder, 1);

        // Fee 1%; refunds at most at 1 gwei and 0.001 ETH a trade.
        old = new SpinBotGuard(REGISTRY, ACCOUNT_V3, address(spinners), admin, treasury, 100, 1 gwei, 0.001 ether, 110_000, 80_000);
        guard = new SpinBotGuardV2(
            REGISTRY, ACCOUNT_V3, address(spinners), admin, treasury, 100, 1 gwei, 0.001 ether, 110_000, 80_000, IGuardState(address(old))
        );
        venue = new RouteVenue();
        coin = venue.market().coin();
        vm.deal(address(venue.market()), 100 ether);
        vm.startPrank(admin);
        old.setOperator(operator, true);
        old.addVenue(address(venue));
        guard.setOperator(operator, true);
        guard.addVenue(address(venue));
        vm.stopPrank();

        // The holder switches the bot on, on the new guard: 0.1 ETH a trade, 0.25 ETH a day.
        vm.startPrank(holder);
        _permit(account, address(guard), true);
        guard.configure(account, SpinBotGuardV2.Limits(0.1 ether, 0.25 ether, uint64(block.timestamp + 30 days)));
        vm.stopPrank();
    }

    modifier forked() {
        if (address(guard) == address(0)) {
            emit log("skipped: set RPC_URL to run the fork tests");
            return;
        }
        _;
    }

    // ── Helpers ─────────────────────────────────────────────────────────

    function _mint(address to, uint256 id) internal returns (address acct) {
        spinners.mint(to, id);
        acct = IRegistryCreate(address(REGISTRY)).createAccount(ACCOUNT_V3, bytes32(0), block.chainid, address(spinners), id);
        vm.deal(acct, 1 ether);
    }

    function _permit(address acct, address caller, bool on) internal {
        address[] memory callers = new address[](1);
        callers[0] = caller;
        bool[] memory perms = new bool[](1);
        perms[0] = on;
        ITokenboundV3(acct).setPermissions(callers, perms);
    }

    /// The holder's move, in one transaction: the new guard on, the old one off.
    function _moveTx(address acct) internal {
        address[] memory callers = new address[](2);
        callers[0] = address(guard);
        callers[1] = address(old);
        bool[] memory perms = new bool[](2);
        perms[0] = true;
        ITokenboundV3(acct).setPermissions(callers, perms);
    }

    function _p(RouteVenue.Kind kind, uint256 amount, bytes32 route) internal pure returns (bytes memory) {
        return abi.encode(RouteVenue.P(kind, amount, 0, route, false));
    }

    function _t(address acct, bytes memory params) internal view returns (SpinBotGuardV2.Trade memory) {
        return SpinBotGuardV2.Trade(acct, venue, params, 0, 0, "");
    }

    function _signed(address acct, bytes memory params, uint256 nonce, uint256 deadline, uint256 key)
        internal
        view
        returns (SpinBotGuardV2.Trade memory t)
    {
        bytes32 digest = guard.tradeDigest(acct, venue, params, nonce, deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        t = SpinBotGuardV2.Trade(acct, venue, params, nonce, deadline, abi.encodePacked(r, s, v));
    }

    function _buy(address acct, uint256 eth, bytes32 route) internal {
        vm.prank(operator);
        guard.trade(_t(acct, _p(RouteVenue.Kind.Buy, eth, route)));
    }

    function _sell(address acct, uint256 coins, bytes32 route) internal {
        vm.prank(operator);
        guard.trade(_t(acct, _p(RouteVenue.Kind.Sell, coins, route)));
    }

    function _level() internal view returns (uint256) {
        return guard.levelNow(account, 0.25 ether);
    }

    // ── What the calls send counts, whatever comes back ─────────────────

    function test_ethThatArrivesDuringABuyDoesNotHideIt() public forked {
        // A buy of 0.2 ETH during which 0.3 ETH reaches the account: the account's ETH goes up.
        bytes memory masked = abi.encode(RouteVenue.P(RouteVenue.Kind.BuyWithInflow, 0.2 ether, 0.3 ether, A, false));
        vm.prank(operator);
        vm.expectRevert(SpinBotGuardV2.OverTradeLimit.selector);
        guard.trade(_t(account, masked));

        // Within the limit it goes through, and counts in the day for what it sent.
        bytes memory small = abi.encode(RouteVenue.P(RouteVenue.Kind.BuyWithInflow, 0.09 ether, 0.3 ether, A, false));
        vm.prank(operator);
        int256 delta = guard.trade(_t(account, small));
        assertEq(delta, 0.21 ether, "the account's ETH went up");
        // The fee is 1% of the trade's ETH: here of what came in over what was sent.
        assertEq(_level(), 0.09 ether + 0.0021 ether, "what was sent, and the fee, count");

        // The day's limit holds too: 0.0921 + 2 x 0.0921 is over 0.25.
        vm.prank(operator);
        guard.trade(_t(account, small));
        vm.prank(operator);
        vm.expectRevert(SpinBotGuardV2.OverDailyLimit.selector);
        guard.trade(_t(account, small));
    }

    function test_withZeroLimitsABuyIsRefusedWhateverComesIn() public forked {
        vm.prank(holder);
        guard.configure(account, SpinBotGuardV2.Limits(0, 0, uint64(block.timestamp + 30 days)));
        bytes memory masked = abi.encode(RouteVenue.P(RouteVenue.Kind.BuyWithInflow, 0.01 ether, 0.3 ether, A, false));
        vm.prank(operator);
        vm.expectRevert(SpinBotGuardV2.NotEnabled.selector);
        guard.trade(_t(account, masked));
    }

    /// The same trades on SpinBotGuard, which measures the account's ETH before and after: they pass uncounted.
    function test_control_theEarlierGuardCountsNothingForThem() public forked {
        vm.startPrank(holder);
        _permit(account, address(old), true);
        old.configure(account, SpinBotGuard.Limits(0, 0, uint64(block.timestamp + 30 days)));
        vm.stopPrank();
        bytes memory masked = abi.encode(RouteVenue.P(RouteVenue.Kind.BuyWithInflow, 0.5 ether, 0.6 ether, A, false));
        vm.prank(operator);
        old.trade(account, venue, masked);
        (, uint192 spentWei) = old.spend(account);
        assertEq(spentWei, 0);
        assertEq(coin.balanceOf(account), 500 ether, "half an ETH bought with both limits at zero");
    }

    function test_aBuyThatSendsEthBackCountsForWhatItSentAndPaysTheFeeOnWhatItSpent() public forked {
        // 0.08 ETH sent, 0.03 kept by the market, 0.05 sent back.
        bytes memory params = abi.encode(RouteVenue.P(RouteVenue.Kind.BuyKeeping, 0.08 ether, 0.03 ether, A, false));
        vm.prank(operator);
        int256 delta = guard.trade(_t(account, params));
        assertEq(delta, -0.03 ether);
        assertEq(treasury.balance, 0.0003 ether, "1% of the 0.03 spent");
        assertEq(_level(), 0.08 ether + 0.0003 ether, "the 0.08 sent counts");
        assertEq(coin.balanceOf(account), 30 ether);
        assertEq(guard.credit(account, address(coin), A), 30 ether);
    }

    // ── The second signature ────────────────────────────────────────────

    function test_withACosignerATradeNeedsItsSignature() public forked {
        vm.prank(admin);
        guard.setCosigner(cosigner);
        bytes memory params = _p(RouteVenue.Kind.Buy, 0.05 ether, A);
        uint256 deadline = block.timestamp + 60;

        (, uint256 otherKey) = makeAddrAndKey("someone else");
        SpinBotGuardV2.Trade memory unsigned = _t(account, params);
        SpinBotGuardV2.Trade memory othersKey = _signed(account, params, 1, deadline, otherKey);
        SpinBotGuardV2.Trade memory late = _signed(account, params, 1, block.timestamp - 1, cosignerKey);
        SpinBotGuardV2.Trade memory good = _signed(account, params, 1, deadline, cosignerKey);
        SpinBotGuardV2.Trade memory second = _signed(account, params, 2, deadline, cosignerKey);

        vm.startPrank(operator);
        vm.expectRevert(SpinBotGuardV2.NotCosigned.selector);
        guard.trade(unsigned); // no signature
        vm.expectRevert(SpinBotGuardV2.NotCosigned.selector);
        guard.trade(othersKey); // another key's
        vm.expectRevert(SpinBotGuardV2.NotCosigned.selector);
        guard.trade(late); // past its deadline
        assertFalse(guard.nonceUsed(1), "a refused trade uses no number");

        guard.trade(good);
        assertEq(coin.balanceOf(account), 50 ether);
        assertTrue(guard.nonceUsed(1));
        vm.expectRevert(SpinBotGuardV2.NotCosigned.selector);
        guard.trade(good); // used once
        guard.trade(second); // a new number: a new trade
        vm.stopPrank();
        assertEq(coin.balanceOf(account), 100 ether);
    }

    function test_theOperatorAloneChangesNothingOfACosignedTrade() public forked {
        vm.prank(admin);
        guard.setCosigner(cosigner);
        uint256 deadline = block.timestamp + 60;
        bytes memory params = _p(RouteVenue.Kind.Buy, 0.05 ether, A);
        SpinBotGuardV2.Trade memory t = _signed(account, params, 7, deadline, cosignerKey);
        address account2 = _mint(holder, 2);
        vm.startPrank(holder);
        _permit(account2, address(guard), true);
        guard.configure(account2, SpinBotGuardV2.Limits(0.1 ether, 0.25 ether, uint64(block.timestamp + 30 days)));
        vm.stopPrank();
        RouteVenue venue2 = new RouteVenue();
        vm.prank(admin);
        guard.addVenue(address(venue2));

        // Other params (the amount, a least amount, the pool): not what was signed.
        SpinBotGuardV2.Trade memory otherParams = _signed(account, params, 7, deadline, cosignerKey);
        otherParams.params = _p(RouteVenue.Kind.Buy, 0.06 ether, A);
        SpinBotGuardV2.Trade memory otherVenue = _signed(account, params, 7, deadline, cosignerKey);
        otherVenue.venue = venue2;
        SpinBotGuardV2.Trade memory otherAccount = _signed(account, params, 7, deadline, cosignerKey);
        otherAccount.account = account2;
        SpinBotGuardV2.Trade memory otherDeadline = _signed(account, params, 7, deadline, cosignerKey);
        otherDeadline.deadline = deadline + 1;
        SpinBotGuardV2.Trade memory otherNonce = _signed(account, params, 7, deadline, cosignerKey);
        otherNonce.nonce = 8;

        vm.startPrank(operator);
        vm.expectRevert(SpinBotGuardV2.NotCosigned.selector);
        guard.trade(otherParams);
        vm.expectRevert(SpinBotGuardV2.NotCosigned.selector);
        guard.trade(otherVenue);
        vm.expectRevert(SpinBotGuardV2.NotCosigned.selector);
        guard.trade(otherAccount);
        vm.expectRevert(SpinBotGuardV2.NotCosigned.selector);
        guard.trade(otherDeadline);
        vm.expectRevert(SpinBotGuardV2.NotCosigned.selector);
        guard.trade(otherNonce);
        assertEq(coin.balanceOf(account) + coin.balanceOf(account2), 0, "nothing was bought");
        // As signed, it runs.
        guard.trade(t);
        vm.stopPrank();
        assertEq(coin.balanceOf(account), 50 ether);
    }

    function test_aSignatureForAnotherGuardOrChainDoesNotHold() public forked {
        SpinBotGuardV2 other = new SpinBotGuardV2(
            REGISTRY, ACCOUNT_V3, address(spinners), admin, treasury, 100, 1 gwei, 0.001 ether, 110_000, 80_000, IGuardState(address(0))
        );
        bytes memory params = _p(RouteVenue.Kind.Buy, 0.05 ether, A);
        uint256 deadline = block.timestamp + 60;
        assertTrue(other.tradeDigest(account, venue, params, 1, deadline) != guard.tradeDigest(account, venue, params, 1, deadline));
        bytes32 here = guard.tradeDigest(account, venue, params, 1, deadline);
        vm.chainId(999);
        assertTrue(guard.tradeDigest(account, venue, params, 1, deadline) != here);
    }

    function test_inABatchAnUnsignedTradeIsSkippedAndPaysNothing() public forked {
        vm.prank(admin);
        guard.setCosigner(cosigner);
        vm.txGasPrice(1 gwei);
        bytes memory params = _p(RouteVenue.Kind.Buy, 0.05 ether, A);
        SpinBotGuardV2.Trade[] memory trades = new SpinBotGuardV2.Trade[](3);
        trades[0] = _signed(account, params, 1, block.timestamp + 60, cosignerKey);
        trades[1] = _t(account, params); // the operator's own
        trades[2] = _signed(account, params, 2, block.timestamp + 60, cosignerKey);
        uint256 before = account.balance;
        vm.prank(operator);
        bool[] memory ok = guard.tradeMany(trades);
        assertTrue(ok[0] && !ok[1] && ok[2]);
        assertEq(coin.balanceOf(account), 100 ether, "two buys");
        // Two buys, their fees and their two refunds, each under the cap: nothing for the skipped one.
        assertLe(before - account.balance, 2 * (0.05 ether + 0.0005 ether + 0.001 ether));
    }

    function test_aCosignedTradeThatFailsInABatchCannotBeSentAgain() public forked {
        vm.prank(admin);
        guard.setCosigner(cosigner);
        vm.txGasPrice(1 gwei);
        // A sell of coins the account does not hold: it reverts in the market.
        SpinBotGuardV2.Trade[] memory trades = new SpinBotGuardV2.Trade[](1);
        trades[0] = _signed(account, _p(RouteVenue.Kind.Sell, 5 ether, A), 9, block.timestamp + 60, cosignerKey);
        vm.prank(operator);
        assertFalse(guard.tradeMany(trades)[0]);
        uint256 afterFirst = account.balance;
        assertLt(afterFirst, 1 ether, "the failed trade paid its own gas, once");
        assertTrue(guard.nonceUsed(9));
        for (uint256 i; i < 5; i++) {
            vm.prank(operator);
            assertFalse(guard.tradeMany(trades)[0]);
        }
        assertEq(account.balance, afterFirst, "sent again, it is skipped and pays nothing");
    }

    function test_theAdminSetsAndRemovesTheCosigner() public forked {
        vm.prank(stranger);
        vm.expectRevert(SpinBotGuardV2.NotAdmin.selector);
        guard.setCosigner(cosigner);
        vm.prank(admin);
        guard.setCosigner(cosigner);
        vm.prank(operator);
        vm.expectRevert(SpinBotGuardV2.NotCosigned.selector);
        guard.trade(_t(account, _p(RouteVenue.Kind.Buy, 0.05 ether, A)));
        // Another key, then none: the admin's to change at any time.
        (address next, uint256 nextKey) = makeAddrAndKey("next cosigner");
        vm.prank(admin);
        guard.setCosigner(next);
        SpinBotGuardV2.Trade memory t = _signed(account, _p(RouteVenue.Kind.Buy, 0.05 ether, A), 1, block.timestamp + 60, nextKey);
        vm.prank(operator);
        guard.trade(t);
        vm.prank(admin);
        guard.setCosigner(address(0));
        _buy(account, 0.05 ether, A);
        assertEq(coin.balanceOf(account), 100 ether);
    }

    // ── The day's level ─────────────────────────────────────────────────

    function test_theDaysLimitDoesNotStartAgainAtMidnight() public forked {
        // One second before midnight UTC: 0.2424 of the day's 0.25 ETH.
        vm.warp((block.timestamp / 1 days + 1) * 1 days - 1);
        vm.prank(holder);
        guard.configure(account, SpinBotGuardV2.Limits(0.1 ether, 0.25 ether, uint64(block.timestamp + 30 days)));
        _buy(account, 0.09 ether, A);
        _buy(account, 0.09 ether, A);
        _buy(account, 0.06 ether, A);
        assertEq(_level(), 0.2424 ether);

        // Two seconds on, a new UTC day: nothing more goes.
        vm.warp(block.timestamp + 2);
        vm.prank(operator);
        vm.expectRevert(SpinBotGuardV2.OverDailyLimit.selector);
        guard.trade(_t(account, _p(RouteVenue.Kind.Buy, 0.09 ether, A)));

        // Half a day on, half the limit has come back; a day on, all of it.
        vm.warp(block.timestamp + 12 hours);
        assertApproxEqAbs(_level(), 0.2424 ether - 0.125 ether, 1e13);
        _buy(account, 0.09 ether, A);
        vm.prank(operator);
        vm.expectRevert(SpinBotGuardV2.OverDailyLimit.selector);
        guard.trade(_t(account, _p(RouteVenue.Kind.Buy, 0.09 ether, A)));
        vm.warp(block.timestamp + 1 days);
        assertEq(_level(), 0);
        _buy(account, 0.09 ether, A);
        _buy(account, 0.09 ether, A);
    }

    function test_aSellsGasRefundCountsInTheDayAndNeverStopsTheSell() public forked {
        _buy(account, 0.09 ether, A);
        _buy(account, 0.09 ether, A);
        _buy(account, 0.06 ether, A);
        uint256 level = _level();
        assertEq(level, 0.2424 ether);

        // Sixty sells, each refunding its gas: together more than what is left of the day.
        vm.txGasPrice(1 gwei);
        uint256 operatorBefore = operator.balance;
        for (uint256 i; i < 60; i++) _sell(account, 1 ether, A);
        uint256 refunded = operator.balance - operatorBefore;
        assertGt(refunded, 0.25 ether - level, "the refunds passed what was left of the day");
        assertEq(_level(), level + refunded, "each one counted");
        assertEq(coin.balanceOf(account), 180 ether, "and every sell went through");

        // The day is over its limit: a buy waits until the level has fallen.
        vm.txGasPrice(0);
        vm.prank(operator);
        vm.expectRevert(SpinBotGuardV2.OverDailyLimit.selector);
        guard.trade(_t(account, _p(RouteVenue.Kind.Buy, 0.001 ether, A)));
    }

    // ── Routes ──────────────────────────────────────────────────────────

    function test_tokensLeaveThroughTheirOwnRouteUnlessTheHolderAllowsEveryRoute() public forked {
        _buy(account, 0.05 ether, A);
        assertEq(guard.credit(account, address(coin), A), 50 ether);
        assertEq(guard.tokenCredit(account, address(coin)), 50 ether);
        assertFalse(guard.anyRoute(account, holder), "at first, only the route that holds the credit");
        vm.prank(operator);
        vm.expectRevert(SpinBotGuardV2.NoCredit.selector);
        guard.trade(_t(account, _p(RouteVenue.Kind.Sell, 10 ether, B)));

        vm.prank(stranger);
        vm.expectRevert(SpinBotGuardV2.NotOwner.selector);
        guard.setAnyRoute(account, true);
        vm.prank(holder);
        guard.setAnyRoute(account, true);
        assertTrue(guard.anyRoute(account, holder));
        _sell(account, 10 ether, B);
        assertEq(guard.tokenCredit(account, address(coin)), 40 ether);
        assertEq(guard.credit(account, address(coin), A), 50 ether, "the other route's credit is as it was");

        // Never more than the bot bought: coins the holder put in stay the holder's.
        vm.prank(address(venue.market()));
        coin.mint(account, 1_000 ether);
        vm.prank(operator);
        vm.expectRevert(SpinBotGuardV2.NoCredit.selector);
        guard.trade(_t(account, _p(RouteVenue.Kind.Sell, 41 ether, B)));
        _sell(account, 40 ether, B);
        assertEq(guard.tokenCredit(account, address(coin)), 0);

        // Back to one route: route A's credit is still there, and the bot bought nothing more.
        vm.prank(holder);
        guard.setAnyRoute(account, false);
        vm.prank(operator);
        vm.expectRevert(SpinBotGuardV2.NoCredit.selector);
        guard.trade(_t(account, _p(RouteVenue.Kind.Sell, 1 ether, A)));
        assertEq(coin.balanceOf(account), 1_000 ether, "the holder's coins were not sold");
    }

    function test_theHolderStillMovesCreditBetweenRoutes() public forked {
        _buy(account, 0.05 ether, A);
        vm.prank(stranger);
        vm.expectRevert(SpinBotGuardV2.NotOwner.selector);
        guard.moveCredit(account, address(coin), A, B, 1);
        vm.startPrank(holder);
        vm.expectRevert(SpinBotGuardV2.NoCredit.selector);
        guard.moveCredit(account, address(coin), A, B, 51 ether);
        guard.moveCredit(account, address(coin), A, B, 20 ether);
        vm.stopPrank();
        assertEq(guard.credit(account, address(coin), A), 30 ether);
        assertEq(guard.credit(account, address(coin), B), 20 ether);
        assertEq(guard.tokenCredit(account, address(coin)), 50 ether);
        _sell(account, 20 ether, B);
        _sell(account, 30 ether, A);
    }

    function test_anOpenRouteNeedsNoCredit() public forked {
        vm.prank(address(venue.market()));
        coin.mint(account, 10 ether);
        vm.prank(operator);
        guard.trade(_t(account, abi.encode(RouteVenue.P(RouteVenue.Kind.Sell, 10 ether, 0, A, true))));
        assertEq(coin.balanceOf(account), 0);
    }

    function test_everyRouteIsTheHoldersOwnSetting_aNewHolderStartsWithOneRoute() public forked {
        vm.prank(holder);
        guard.setAnyRoute(account, true);
        vm.prank(holder);
        spinners.transferFrom(holder, buyer, 1);
        assertFalse(guard.anyRoute(account, buyer));
    }

    // ── A close with the venue's own charge ─────────────────────────────

    function test_aCloseRunsWithZeroLimitsAndOverTheLimits() public forked {
        bytes memory close = _p(RouteVenue.Kind.Close, 0.001 ether, bytes32(0));
        vm.prank(holder);
        guard.configure(account, SpinBotGuardV2.Limits(0, 0, uint64(block.timestamp + 30 days)));
        vm.prank(operator);
        guard.trade(_t(account, close));
        assertEq(address(venue.market()).balance, 100 ether + 0.001 ether, "the venue's charge was paid");

        // More than the venue says a close costs is a spend like any other.
        vm.prank(operator);
        vm.expectRevert(SpinBotGuardV2.NotEnabled.selector);
        guard.trade(_t(account, _p(RouteVenue.Kind.Close, 0.0011 ether, bytes32(0))));
        // And a venue that says nothing has no such trade.
        ThiefAdapter plain = new ThiefAdapter();
        vm.prank(admin);
        guard.addVenue(address(plain));
        vm.prank(operator);
        vm.expectRevert(SpinBotGuardV2.NotEnabled.selector);
        guard.trade(SpinBotGuardV2.Trade(account, plain, abi.encode(stranger, 0.001 ether), 0, 0, ""));

        // With the day used up, the close still runs, and counts.
        vm.prank(holder);
        guard.configure(account, SpinBotGuardV2.Limits(0.1 ether, 0.1 ether, uint64(block.timestamp + 30 days)));
        _buy(account, 0.097 ether, A);
        vm.prank(operator);
        vm.expectRevert(SpinBotGuardV2.OverDailyLimit.selector);
        guard.trade(_t(account, _p(RouteVenue.Kind.Buy, 0.002 ether, A)));
        uint256 level = guard.levelNow(account, 0.1 ether);
        vm.prank(operator);
        guard.trade(_t(account, close));
        assertEq(guard.levelNow(account, 0.1 ether), level + 0.001 ether + 0.00001 ether);
    }

    // ── A sale's fee ────────────────────────────────────────────────────

    function test_anAccountThatRunsCodeOnReceivingEthSellsNothingThroughTheBot() public forked {
        _buy(account, 0.05 ether, A);
        bytes4[] memory selectors = new bytes4[](1);
        address[] memory implementations = new address[](1);
        implementations[0] = address(new Quiet());
        vm.prank(holder);
        ITokenboundOverrides(account).setOverrides(selectors, implementations);
        vm.prank(operator);
        vm.expectRevert(SpinBotGuardV2.ReceiveOverride.selector);
        guard.trade(_t(account, _p(RouteVenue.Kind.Sell, 10 ether, A)));
        // Without it, the sale runs and pays its fee.
        implementations[0] = address(0);
        vm.prank(holder);
        ITokenboundOverrides(account).setOverrides(selectors, implementations);
        uint256 before = treasury.balance;
        _sell(account, 10 ether, A);
        assertEq(treasury.balance - before, 0.0001 ether, "1% of the 0.01 ETH the sale brought");
    }

    // ── The holder at the top ───────────────────────────────────────────

    function test_aSpinnerInAnotherSpinnersAccountIsItsTopHoldersToSet() public forked {
        // Spinner 2 is in Spinner 1's account; the holder of Spinner 1 is at the top.
        address inner = _mint(account, 2);
        vm.startPrank(holder);
        _permit(inner, address(guard), true);
        guard.configure(inner, SpinBotGuardV2.Limits(0.1 ether, 0.25 ether, uint64(block.timestamp + 30 days)));
        vm.stopPrank();
        _buy(inner, 0.05 ether, A);
        assertEq(coin.balanceOf(inner), 50 ether);

        // Spinner 1 is sold: Spinner 2 did not move, and the bot stops on the seller's settings.
        vm.prank(holder);
        spinners.transferFrom(holder, buyer, 1);
        vm.prank(operator);
        vm.expectRevert(SpinBotGuardV2.NotEnabled.selector);
        guard.trade(_t(inner, _p(RouteVenue.Kind.Buy, 0.05 ether, A)));
        (,, uint64 expiresAt) = guard.limits(inner, buyer);
        assertEq(expiresAt, 0, "the buyer has set nothing");
        vm.prank(holder);
        vm.expectRevert(SpinBotGuardV2.NotOwner.selector);
        guard.configure(inner, SpinBotGuardV2.Limits(1 ether, 1 ether, uint64(block.timestamp + 30 days)));

        // The buyer switches it on.
        vm.startPrank(buyer);
        _permit(inner, address(guard), true);
        guard.configure(inner, SpinBotGuardV2.Limits(0.1 ether, 0.25 ether, uint64(block.timestamp + 30 days)));
        vm.stopPrank();
        _sell(inner, 50 ether, A);
    }

    // ── The guardian ────────────────────────────────────────────────────

    function test_theGuardianStopsThingsAndStartsNothing() public forked {
        vm.prank(stranger);
        vm.expectRevert(SpinBotGuardV2.NotAdmin.selector);
        guard.setGuardian(guardian);
        vm.prank(admin);
        guard.setGuardian(guardian);

        vm.startPrank(stranger);
        vm.expectRevert(SpinBotGuardV2.NotAdmin.selector);
        guard.pause();
        vm.expectRevert(SpinBotGuardV2.NotAdmin.selector);
        guard.removeVenue(address(venue));
        vm.expectRevert(SpinBotGuardV2.NotAdmin.selector);
        guard.removeOperator(operator);
        vm.stopPrank();

        vm.startPrank(guardian);
        guard.pause();
        assertTrue(guard.paused());
        guard.removeVenue(address(venue));
        assertFalse(guard.isVenue(address(venue)));
        guard.removeOperator(operator);
        assertFalse(guard.isOperator(operator));

        vm.expectRevert(SpinBotGuardV2.NotAdmin.selector);
        guard.setPaused(false);
        vm.expectRevert(SpinBotGuardV2.NotAdmin.selector);
        guard.addVenue(address(venue));
        vm.expectRevert(SpinBotGuardV2.NotAdmin.selector);
        guard.setOperator(operator, true);
        vm.expectRevert(SpinBotGuardV2.NotAdmin.selector);
        guard.setCosigner(address(0));
        vm.expectRevert(SpinBotGuardV2.NotAdmin.selector);
        guard.setGuardian(guardian);
        vm.expectRevert(SpinBotGuardV2.NotAdmin.selector);
        guard.setAdmin(guardian);
        vm.expectRevert(SpinBotGuardV2.NotAdmin.selector);
        guard.setFee(0);
        vm.expectRevert(SpinBotGuardV2.NotAdmin.selector);
        guard.setTreasury(guardian);
        vm.expectRevert(SpinBotGuardV2.NotAdmin.selector);
        guard.setGasCaps(1, 1);
        vm.expectRevert(SpinBotGuardV2.NotAdmin.selector);
        guard.withdrawEth(0);
        vm.stopPrank();

        // The admin starts it all again.
        vm.startPrank(admin);
        guard.setPaused(false);
        guard.addVenue(address(venue));
        guard.setOperator(operator, true);
        vm.stopPrank();
        _buy(account, 0.05 ether, A);
    }

    // ── The admin ───────────────────────────────────────────────────────

    function test_theAdminHasEveryFunctionOfTheEarlierGuard_withNoCeilingButTheWhole() public forked {
        vm.startPrank(admin);
        guard.setGasCaps(type(uint256).max, type(uint256).max);
        assertEq(guard.maxGasPrice(), type(uint256).max);
        assertEq(guard.maxGasRefund(), type(uint256).max);
        guard.setGasOverhead(type(uint32).max, type(uint32).max);
        assertEq(guard.batchGasOverhead(), type(uint32).max);
        guard.setTradeGasLimit(type(uint256).max);
        guard.setFee(10_000);
        vm.expectRevert(SpinBotGuardV2.FeeTooHigh.selector);
        guard.setFee(10_001);
        guard.addVenue(stranger);
        guard.removeVenue(stranger);
        guard.setOperator(stranger, true);
        guard.setOperator(stranger, false);
        guard.setPaused(true);
        guard.setPaused(false);
        guard.setTreasury(stranger);
        vm.deal(address(guard), 1 ether);
        guard.withdrawEth(1 ether);
        assertEq(stranger.balance, 1 ether, "to the treasury");
        vm.stopPrank();
        vm.prank(address(venue.market()));
        coin.mint(address(guard), 5 ether);
        vm.startPrank(admin);
        guard.withdrawToken(address(coin), 5 ether);
        assertEq(coin.balanceOf(stranger), 5 ether);
        guard.setCollection(stranger);
        vm.expectRevert(SpinBotGuardV2.ZeroCollection.selector);
        guard.setCollection(address(0));
        guard.setAdmin(stranger);
        vm.stopPrank();
        assertEq(guard.admin(), stranger);
    }

    // ── Moving from the earlier guard ───────────────────────────────────

    /// An account on the earlier guard: 0.1 ETH a trade, 0.25 a day, 30 days; a buy on route A today.
    function _onOld(uint256 id) internal returns (address acct) {
        acct = _mint(holder, id);
        vm.startPrank(holder);
        _permit(acct, address(old), true);
        old.configure(acct, SpinBotGuard.Limits(0.1 ether, 0.25 ether, uint64(block.timestamp + 30 days)));
        vm.stopPrank();
        vm.prank(operator);
        old.trade(acct, venue, _p(RouteVenue.Kind.Buy, 0.09 ether, A));
    }

    function test_theHoldersMoveIsOneTransaction_limitsCreditsAndTheDayFollow() public forked {
        address acct = _onOld(2);
        (, uint192 spentOld) = old.spend(acct);
        assertEq(spentOld, 0.0909 ether);
        assertEq(old.credit(acct, address(coin), A), 90 ether);

        // Before the move the new guard already shows what it will take over, and trades nothing.
        (uint128 maxTrade, uint128 maxDaily, uint64 expiresAt) = guard.limits(acct, holder);
        assertEq(maxTrade, 0.1 ether);
        assertEq(maxDaily, 0.25 ether);
        assertEq(expiresAt, block.timestamp + 30 days);
        assertEq(guard.credit(acct, address(coin), A), 90 ether);
        assertFalse(guard.moved(acct, holder));

        vm.prank(holder);
        _moveTx(acct);

        // The earlier guard is out ...
        vm.prank(operator);
        vm.expectRevert();
        old.trade(acct, venue, _p(RouteVenue.Kind.Buy, 0.01 ether, A));
        // ... and the new one goes on from where it was: the same limits, the day's count, the credit.
        vm.expectEmit(address(guard));
        emit SpinBotGuardV2.Configured(acct, holder, SpinBotGuardV2.Limits(0.1 ether, 0.25 ether, uint64(block.timestamp + 30 days)));
        vm.expectEmit(address(guard));
        emit SpinBotGuardV2.Moved(acct, holder);
        _buy(acct, 0.09 ether, A);
        assertTrue(guard.moved(acct, holder));
        assertEq(guard.levelNow(acct, 0.25 ether), 0.0909 ether * 2, "today's count on the earlier guard came with it");
        vm.prank(operator);
        vm.expectRevert(SpinBotGuardV2.OverDailyLimit.selector);
        guard.trade(_t(acct, _p(RouteVenue.Kind.Buy, 0.07 ether, A)));
        assertEq(guard.credit(acct, address(coin), A), 180 ether, "the earlier credit and the new buy");
        assertEq(guard.tokenCredit(acct, address(coin)), 180 ether);
        _sell(acct, 180 ether, A);
        assertEq(coin.balanceOf(acct), 0, "the coins bought on the earlier guard sell through the new one");
        // No credit is counted twice: coins the holder puts in afterwards are not the bot's to sell.
        vm.prank(address(venue.market()));
        coin.mint(acct, 10 ether);
        vm.prank(operator);
        vm.expectRevert(SpinBotGuardV2.NoCredit.selector);
        guard.trade(_t(acct, _p(RouteVenue.Kind.Sell, 1 ether, A)));
    }

    function test_theNewGuardTradesForNoAccountTheEarlierOneStillCan() public forked {
        address acct = _onOld(2);
        // Permitted on both, and even configured on the new one: one guard at a time.
        vm.startPrank(holder);
        _permit(acct, address(guard), true);
        guard.configure(acct, SpinBotGuardV2.Limits(0.1 ether, 0.25 ether, uint64(block.timestamp + 30 days)));
        vm.stopPrank();
        vm.prank(operator);
        vm.expectRevert(SpinBotGuardV2.PredecessorPermitted.selector);
        guard.trade(_t(acct, _p(RouteVenue.Kind.Buy, 0.01 ether, A)));
        vm.prank(holder);
        vm.expectRevert(SpinBotGuardV2.PredecessorPermitted.selector);
        guard.moveCredit(acct, address(coin), A, B, 1 ether);
        bytes32[] memory routes = new bytes32[](1);
        routes[0] = A;
        vm.expectRevert(SpinBotGuardV2.PredecessorPermitted.selector);
        guard.importCredit(acct, address(coin), routes);
        // The earlier guard goes on meanwhile.
        vm.prank(operator);
        old.trade(acct, venue, _p(RouteVenue.Kind.Buy, 0.01 ether, A));

        vm.prank(holder);
        _permit(acct, address(old), false);
        _buy(acct, 0.01 ether, A);
        assertEq(guard.credit(acct, address(coin), A), 110 ether);
    }

    function test_limitsTheHolderSetHereAreKeptOverTheEarlierOnes() public forked {
        address acct = _onOld(2);
        vm.startPrank(holder);
        guard.configure(acct, SpinBotGuardV2.Limits(0.02 ether, 0.5 ether, uint64(block.timestamp + 5 days)));
        _moveTx(acct);
        vm.stopPrank();
        vm.prank(operator);
        vm.expectRevert(SpinBotGuardV2.OverTradeLimit.selector);
        guard.trade(_t(acct, _p(RouteVenue.Kind.Buy, 0.05 ether, A)));
        _buy(acct, 0.01 ether, A);
        (uint128 maxTrade, uint128 maxDaily, uint64 expiresAt) = guard.limits(acct, holder);
        assertEq(maxTrade, 0.02 ether);
        assertEq(maxDaily, 0.5 ether);
        assertEq(expiresAt, block.timestamp + 5 days);
    }

    function test_yesterdaysCountOnTheEarlierGuardDoesNotCome() public forked {
        address acct = _onOld(2);
        vm.warp((block.timestamp / 1 days + 1) * 1 days + 1);
        vm.prank(holder);
        _moveTx(acct);
        _buy(acct, 0.09 ether, A);
        assertEq(guard.levelNow(acct, 0.25 ether), 0.0909 ether, "the earlier guard counted nothing today");
    }

    function test_creditsComeRouteByRoute_onATradeOnTheHoldersMoveOrOnAnyonesCall() public forked {
        address acct = _onOld(2);
        vm.prank(operator);
        old.trade(acct, venue, _p(RouteVenue.Kind.Buy, 0.05 ether, B));
        vm.prank(holder);
        _moveTx(acct);

        // Anyone reads route B in, once.
        bytes32[] memory routes = new bytes32[](1);
        routes[0] = B;
        vm.expectEmit(address(guard));
        emit SpinBotGuardV2.CreditImported(acct, address(coin), B, 50 ether);
        vm.prank(stranger);
        guard.importCredit(acct, address(coin), routes);
        assertEq(guard.tokenCredit(acct, address(coin)), 50 ether);
        vm.recordLogs();
        guard.importCredit(acct, address(coin), routes);
        assertEq(vm.getRecordedLogs().length, 0, "a second call reads nothing");
        assertEq(guard.credit(acct, address(coin), B), 50 ether);

        // The holder's move of credit reads both its routes in.
        vm.prank(holder);
        guard.moveCredit(acct, address(coin), A, B, 40 ether);
        assertEq(guard.credit(acct, address(coin), A), 50 ether);
        assertEq(guard.credit(acct, address(coin), B), 90 ether);
        assertEq(guard.tokenCredit(acct, address(coin)), 140 ether);
        _sell(acct, 90 ether, B);
        _sell(acct, 50 ether, A);
    }

    function test_withEveryRouteAllowedOnlyCreditsReadInCount() public forked {
        address acct = _onOld(2);
        vm.startPrank(holder);
        _moveTx(acct);
        guard.setAnyRoute(acct, true);
        vm.stopPrank();
        // Route A's credit has not been read in: a sale through B finds none.
        vm.prank(operator);
        vm.expectRevert(SpinBotGuardV2.NoCredit.selector);
        guard.trade(_t(acct, _p(RouteVenue.Kind.Sell, 10 ether, B)));
        bytes32[] memory routes = new bytes32[](1);
        routes[0] = A;
        guard.importCredit(acct, address(coin), routes);
        _sell(acct, 90 ether, B);
    }

    function test_anAccountThatWasNeverOnTheEarlierGuardStartsHere() public forked {
        // setUp's account: configured here, never on the earlier guard.
        assertFalse(guard.moved(account, holder));
        _buy(account, 0.05 ether, A);
        assertTrue(guard.moved(account, holder));
        assertEq(_level(), 0.0505 ether);
    }

    function test_aNewHolderTakesNoSettingsOverFromEitherGuard() public forked {
        address acct = _onOld(2);
        vm.prank(holder);
        _moveTx(acct);
        _buy(acct, 0.01 ether, A);
        vm.prank(holder);
        spinners.transferFrom(holder, buyer, 2);
        // Permission and limits are the seller's: the bot is off for the buyer.
        vm.prank(operator);
        vm.expectRevert(SpinBotGuardV2.NotEnabled.selector);
        guard.trade(_t(acct, _p(RouteVenue.Kind.Sell, 1 ether, A)));
        vm.startPrank(buyer);
        _permit(acct, address(guard), true);
        guard.configure(acct, SpinBotGuardV2.Limits(0.1 ether, 0.25 ether, uint64(block.timestamp + 30 days)));
        vm.stopPrank();
        // The account's credits are the account's: they came with the Spinner, as on the earlier guard.
        _sell(acct, 100 ether, A);
    }

    function test_theTwoGuardsRunSideBySide_eachForItsOwnAccounts() public forked {
        address stays = _onOld(2);
        address moves = _onOld(3);
        vm.prank(holder);
        _moveTx(moves);
        _buy(moves, 0.05 ether, A);
        vm.prank(operator);
        old.trade(stays, venue, _p(RouteVenue.Kind.Buy, 0.05 ether, A));
        vm.prank(operator);
        old.trade(stays, venue, _p(RouteVenue.Kind.Sell, 140 ether, A));
        _sell(moves, 140 ether, A);
        assertEq(coin.balanceOf(stays), 0);
        assertEq(coin.balanceOf(moves), 0);
    }

    function test_aGuardWithNoPredecessorAsksNothingOfOne() public forked {
        SpinBotGuardV2 first = new SpinBotGuardV2(
            REGISTRY, ACCOUNT_V3, address(spinners), admin, treasury, 100, 1 gwei, 0.001 ether, 110_000, 80_000, IGuardState(address(0))
        );
        vm.startPrank(admin);
        first.setOperator(operator, true);
        first.addVenue(address(venue));
        vm.stopPrank();
        address acct = _onOld(2); // still permitted on the earlier guard: no matter to this one
        vm.startPrank(holder);
        _permit(acct, address(first), true);
        first.configure(acct, SpinBotGuardV2.Limits(0.1 ether, 0.25 ether, uint64(block.timestamp + 30 days)));
        vm.stopPrank();
        vm.prank(operator);
        first.trade(SpinBotGuardV2.Trade(acct, venue, _p(RouteVenue.Kind.Buy, 0.05 ether, A), 0, 0, ""));
        assertEq(first.credit(acct, address(coin), A), 50 ether, "its own credit only");
    }

    /// A later guard reads this one as this one reads the earlier: the same three views.
    function test_aLaterGuardMovesAccountsFromThisOneTheSameWay() public forked {
        address acct = _onOld(2);
        vm.prank(holder);
        _moveTx(acct);
        _buy(acct, 0.05 ether, A); // 140 coins of credit on A here, 90 of them read in
        SpinBotGuardV2 next = new SpinBotGuardV2(
            REGISTRY, ACCOUNT_V3, address(spinners), admin, treasury, 100, 1 gwei, 0.001 ether, 110_000, 80_000, IGuardState(address(guard))
        );
        vm.startPrank(admin);
        next.setOperator(operator, true);
        next.addVenue(address(venue));
        vm.stopPrank();
        address[] memory callers = new address[](2);
        callers[0] = address(next);
        callers[1] = address(guard);
        bool[] memory perms = new bool[](2);
        perms[0] = true;
        vm.prank(holder);
        ITokenboundV3(acct).setPermissions(callers, perms);
        (uint128 maxTrade,,) = next.limits(acct, holder);
        assertEq(maxTrade, 0.1 ether);
        assertEq(next.credit(acct, address(coin), A), 140 ether);
        vm.prank(operator);
        next.trade(SpinBotGuardV2.Trade(acct, venue, _p(RouteVenue.Kind.Sell, 140 ether, A), 0, 0, ""));
        assertEq(coin.balanceOf(acct), 0);
    }
}
