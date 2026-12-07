// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {SpinBotGuard, IERC6551Registry} from "../../src/bots/SpinBotGuard.sol";
import {SpinBotGuardV2, IGuardState} from "../../src/bots/SpinBotGuardV2.sol";
import {IVenueAdapter} from "../../src/bots/IVenueAdapter.sol";
import {UniswapAdapter} from "../../src/bots/adapters/UniswapAdapter.sol";
import {PairLaunchAdapter} from "../../src/bots/adapters/PairLaunchAdapter.sol";
import {IERC20} from "../../src/interfaces/IERC20.sol";
import {ThiefAdapter, ITokenboundV3} from "./SpinBotGuard.t.sol";

interface ILiveSpinners {
    function ownerOf(uint256 tokenId) external view returns (address);
    function isActive(uint256 tokenId) external view returns (bool);
}

interface ILivePermissions {
    function permissions(address holder, address caller) external view returns (bool);
}

/**
 * The move of every account on the deployed SpinBotGuard to a SpinBotGuardV2 that names it as its
 * predecessor, on a fork of Robinhood Chain at a pinned block: the deployed guard, collection,
 * Tokenbound accounts and venue adapters, and each account as its holder left it. The ids are every
 * Spinner whose account permitted the deployed guard at that block; the holdings are every token a
 * permitted account still held with a credit on a route that is not open.
 */
contract GuardMigrationFork is Test {
    IERC6551Registry constant REGISTRY = IERC6551Registry(0x000000006551c19487814612e58FE06813775758);
    address constant ACCOUNT_V3 = 0x41C8f39463A868d3A88af00cd0fe7102F30E44eC;
    SpinBotGuard constant OLD = SpinBotGuard(0xC82694a63cCf7b65d911d2Ad132159f8506d439b);
    address constant SPINNERS = 0xcdbCe79E9a7C6815E7E2926F410A92ab666FDFB5;
    address constant UNISWAP = 0x3A6FaD0d90088c92E4947Be2b5a8575d43bD9844;
    address constant PAIR_LAUNCH = 0x2481B32D8579b0343488210631CA1406E34241C9;
    uint256 constant PINNED_BLOCK = 132224361;
    /// How many of the ids had the bot on at the pinned block (permission, limits in date, an active Spinner).
    uint256 constant ENABLED = 24;

    struct Holding {
        uint256 id;
        address token;
        bytes32 route;
        address venue;
        /// The params of a buy the account made on this route.
        bytes buy;
    }

    uint256[] ids = [11, 12, 35, 52, 61, 62, 68, 72, 74, 75, 82, 86, 229, 251, 291, 292, 326, 419, 464, 490, 665, 680, 708, 719, 767, 768, 770, 781, 782, 830, 868, 888, 987];
    Holding[] holdings;

    SpinBotGuardV2 guard;
    ThiefAdapter ping;
    address admin = makeAddr("admin");
    address operator = makeAddr("operator");
    address sink = makeAddr("sink");

    function setUp() public {
        string memory rpc = vm.envOr("RPC_URL", string(""));
        if (bytes(rpc).length == 0) return; // every test below skips
        vm.createSelectFork(rpc, PINNED_BLOCK);
        vm.etch(0x000000000000000000000000000000000000006C, "");

        holdings.push(Holding(768, 0x48bD953802347a32121e670053b81A7BF2471111, 0x66099deda40d5e618597530da7c5d76cde03bced8386a8462127cde41f735946, 0x2481B32D8579b0343488210631CA1406E34241C9, hex"0000000000000000000000000000000000000000000000000000000000000002000000000000000000000000000000000000000000000000000000000000000100000000000000000000000048bd953802347a32121e670053b81a7bf2471111000000000000000000000000000000000000000000000000008e1bc9bf04000000000000000000000000000000000000000000000002e8a0c2e9ef0364cccccc0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000100000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000bb8000000000000000000000000000000000000000000000000000000000000003c0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000"));
        holdings.push(Holding(767, 0x4497957BacC03d67012DEc81b27FAECe952b1111, 0x9ed7ed1de78585d71ea4a0624bf67cf84387db791d4b8dc15e619cf667e10f3f, 0x3A6FaD0d90088c92E4947Be2b5a8575d43bD9844, hex"000000000000000000000000000000000000000000000000000000000000000100000000000000000000000000000000000000000000000000000000000000010000000000000000000000004497957bacc03d67012dec81b27faece952b11110000000000000000000000000000000000000000000000000000000000000bb8000000000000000000000000000000000000000000000000000000000000003c00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000002386f26fc10000000000000000000000000000000000000000000000002270145f34d43b666666"));
        holdings.push(Holding(888, 0x4497957BacC03d67012DEc81b27FAECe952b1111, 0x9ed7ed1de78585d71ea4a0624bf67cf84387db791d4b8dc15e619cf667e10f3f, 0x3A6FaD0d90088c92E4947Be2b5a8575d43bD9844, hex"000000000000000000000000000000000000000000000000000000000000000100000000000000000000000000000000000000000000000000000000000000010000000000000000000000004497957bacc03d67012dec81b27faece952b11110000000000000000000000000000000000000000000000000000000000000bb8000000000000000000000000000000000000000000000000000000000000003c000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000522810a26e50000000000000000000000000000000000000000000000080f312ac9404340000000"));
        holdings.push(Holding(74, 0x18E674231A58c239Dc7DaeDcffE15Ec3A24cff5c, 0x4b6a67386108b7085abf941cab2c3b817fff57f1d3360dbe9968fee33887a015, 0x3A6FaD0d90088c92E4947Be2b5a8575d43bD9844, hex"0000000000000000000000000000000000000000000000000000000000000001000000000000000000000000000000000000000000000000000000000000000100000000000000000000000018e674231a58c239dc7daedcffe15ec3a24cff5c00000000000000000000000000000000000000000000000000000000000009c400000000000000000000000000000000000000000000000000000000000000190000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000002d79883d20000000000000000000000000000000000000000000000000003b5d26771284f266"));

        // The new guard, with the deployed one's own settings and the deployed adapters as its venues.
        guard = new SpinBotGuardV2(
            REGISTRY,
            ACCOUNT_V3,
            SPINNERS,
            admin,
            OLD.treasury(),
            OLD.feeBps(),
            OLD.maxGasPrice(),
            OLD.maxGasRefund(),
            OLD.gasOverhead(),
            OLD.batchGasOverhead(),
            IGuardState(address(OLD))
        );
        ping = new ThiefAdapter();
        vm.startPrank(admin);
        guard.setOperator(operator, true);
        guard.addVenue(address(ping));
        guard.addVenue(UNISWAP);
        guard.addVenue(PAIR_LAUNCH);
        vm.stopPrank();
        // The same test venue and operator on the deployed guard, to ask it the same question.
        vm.startPrank(OLD.admin());
        OLD.setOperator(operator, true);
        OLD.addVenue(address(ping));
        vm.stopPrank();
    }

    modifier forked() {
        if (address(guard) == address(0)) {
            emit log("skipped: set RPC_URL to run the fork tests");
            return;
        }
        _;
    }

    function _account(uint256 id) internal view returns (address holder, address acct) {
        holder = ILiveSpinners(SPINNERS).ownerOf(id);
        acct = REGISTRY.account(ACCOUNT_V3, bytes32(0), block.chainid, SPINNERS, id);
    }

    /// The holder's move, in one transaction: the new guard on, the deployed one off.
    function _move(address holder, address acct) internal {
        address[] memory callers = new address[](2);
        callers[0] = address(guard);
        callers[1] = address(OLD);
        bool[] memory perms = new bool[](2);
        perms[0] = true;
        vm.prank(holder);
        ITokenboundV3(acct).setPermissions(callers, perms);
    }

    function _trade(address acct, address venue, bytes memory params) internal pure returns (SpinBotGuardV2.Trade memory) {
        return SpinBotGuardV2.Trade(acct, IVenueAdapter(venue), params, 0, 0, "");
    }

    function test_everyAccountOnTheDeployedGuardMovesInOneTransaction() public forked {
        uint256 enabled;
        for (uint256 i; i < ids.length; i++) {
            if (_movesAndAnswersAsBefore(ids[i])) enabled++;
        }
        assertEq(enabled, ENABLED, "every account with the bot on trades through the new guard");
    }

    struct Before {
        uint128 maxTrade;
        uint128 maxDaily;
        uint64 expiresAt;
        uint64 day;
        uint192 spentWei;
        bool ok;
        bytes4 err;
    }

    /// What the deployed guard holds for the account, and what it answers to a spend of one wei, now.
    function _before(address holder, address acct, bytes memory spendOneWei) internal returns (Before memory b) {
        (b.maxTrade, b.maxDaily, b.expiresAt) = OLD.limits(acct, holder);
        (b.day, b.spentWei) = OLD.spend(acct);
        uint256 snapshot = vm.snapshotState();
        vm.prank(operator);
        (bool ok, bytes memory err) = address(OLD).call(abi.encodeCall(OLD.trade, (acct, ping, spendOneWei)));
        vm.revertToState(snapshot);
        b.ok = ok;
        b.err = bytes4(err);
    }

    function _sameLimits(address holder, address acct, Before memory b) internal view {
        (uint128 t, uint128 d, uint64 e) = guard.limits(acct, holder);
        assertEq(t, b.maxTrade);
        assertEq(d, b.maxDaily);
        assertEq(e, b.expiresAt);
    }

    /// One account's move. Returns whether the bot is on for it.
    function _movesAndAnswersAsBefore(uint256 id) internal returns (bool) {
        bytes memory spendOneWei = abi.encode(sink, uint256(1));
        (address holder, address acct) = _account(id);
        assertTrue(ILivePermissions(acct).permissions(holder, address(OLD)), "on the deployed guard");
        vm.deal(acct, acct.balance + 0.01 ether);
        Before memory b = _before(holder, acct, spendOneWei);

        // The new guard shows the same limits, and trades nothing while the deployed one still can.
        _sameLimits(holder, acct, b);
        SpinBotGuardV2.Trade memory spend = _trade(acct, address(ping), spendOneWei);
        // (A Spinner that is not active is refused for that first, as on the deployed guard.)
        bytes4 refusal =
            ILiveSpinners(SPINNERS).isActive(id) ? SpinBotGuardV2.PredecessorPermitted.selector : SpinBotGuardV2.NotActive.selector;
        vm.prank(operator);
        vm.expectRevert(refusal);
        guard.trade(spend);

        _move(holder, acct);

        // The deployed guard is out, and the new one gives the answer the deployed one gave.
        vm.prank(operator);
        vm.expectRevert();
        OLD.trade(acct, ping, spendOneWei);
        vm.prank(operator);
        (bool ok, bytes memory err) = address(guard).call(abi.encodeCall(guard.trade, (spend)));
        assertEq(ok, b.ok, "the same answer as the deployed guard");
        if (!ok) {
            assertEq(bytes4(err), b.err, "for the same reason");
            return false;
        }
        assertTrue(guard.moved(acct, holder));
        _sameLimits(holder, acct, b);
        assertEq(
            guard.levelNow(acct, b.maxDaily),
            (b.day == block.timestamp / 1 days ? b.spentWei : 0) + 1,
            "the day goes on from the deployed guard's count"
        );
        return true;
    }

    /// The sell of all the account holds of a holding, through the pool it was bought in.
    function _sellAll(Holding memory h, address acct) internal view returns (bytes memory) {
        uint256 balance = IERC20(h.token).balanceOf(acct);
        if (h.venue == UNISWAP) {
            UniswapAdapter.Params memory p = abi.decode(h.buy, (UniswapAdapter.Params));
            p.buy = false;
            p.amountIn = balance;
            p.minOut = 1;
            return abi.encode(p);
        }
        PairLaunchAdapter.Params memory q = abi.decode(h.buy, (PairLaunchAdapter.Params));
        q.buy = false;
        q.amountIn = balance;
        q.minOut = 1;
        q.pairOut = 0;
        return abi.encode(q);
    }

    function test_theTokensBoughtOnTheDeployedGuardSellThroughTheNewOne() public forked {
        for (uint256 i; i < holdings.length; i++) {
            Holding memory h = holdings[i];
            (address holder, address acct) = _account(h.id);
            uint256 balance = IERC20(h.token).balanceOf(acct);
            uint256 credit = OLD.credit(acct, h.token, h.route);
            assertGt(balance, 0, "the account holds the token");
            assertGe(credit, balance, "with the credit to sell it on the deployed guard");
            assertEq(guard.credit(acct, h.token, h.route), credit, "the new guard shows it");

            _move(holder, acct);
            // The bot must be on: a holder whose limits are out of date sets new ones, as on any guard.
            (,, uint64 expiresAt) = guard.limits(acct, holder);
            if (expiresAt <= block.timestamp) {
                vm.prank(holder);
                guard.configure(acct, SpinBotGuardV2.Limits(0.05 ether, 1 ether, uint64(block.timestamp + 30 days)));
            }
            assertTrue(ILiveSpinners(SPINNERS).isActive(h.id), "an active Spinner");

            uint256 ethBefore = acct.balance;
            uint256 treasuryBefore = OLD.treasury().balance;
            SpinBotGuardV2.Trade memory sell = _trade(acct, h.venue, _sellAll(h, acct));
            vm.prank(operator);
            guard.trade(sell);
            assertEq(IERC20(h.token).balanceOf(acct), 0, "all sold");
            assertGt(acct.balance, ethBefore, "for ETH in the account");
            assertGt(OLD.treasury().balance, treasuryBefore, "less the fee");
            assertEq(guard.credit(acct, h.token, h.route), credit - balance, "and the credit is used");
            emit log_named_uint("Spinner", h.id);
            emit log_named_uint("  ETH from the sale (wei)", acct.balance - ethBefore);
        }
    }

    /// Without the predecessor there is no credit, and the same sale is refused: the credit is what carries it.
    function test_control_aGuardThatReadsNoPredecessorRefusesTheSameSale() public forked {
        SpinBotGuardV2 alone = new SpinBotGuardV2(
            REGISTRY, ACCOUNT_V3, SPINNERS, admin, OLD.treasury(), 50, 1 gwei, 0.001 ether, 85_000, 80_000, IGuardState(address(0))
        );
        vm.startPrank(admin);
        alone.setOperator(operator, true);
        alone.addVenue(UNISWAP);
        alone.addVenue(PAIR_LAUNCH);
        vm.stopPrank();
        Holding memory h = holdings[0];
        (address holder, address acct) = _account(h.id);
        address[] memory callers = new address[](1);
        callers[0] = address(alone);
        bool[] memory perms = new bool[](1);
        perms[0] = true;
        vm.startPrank(holder);
        ITokenboundV3(acct).setPermissions(callers, perms);
        alone.configure(acct, SpinBotGuardV2.Limits(0.05 ether, 1 ether, uint64(block.timestamp + 30 days)));
        vm.stopPrank();
        SpinBotGuardV2.Trade memory sell = _trade(acct, h.venue, _sellAll(h, acct));
        vm.prank(operator);
        vm.expectRevert(SpinBotGuardV2.NoCredit.selector);
        alone.trade(sell);
    }

    /// A buy and a sell in a live pool through the deployed adapter, on each guard: what each costs in gas.
    function test_aBuyAndASellInALivePoolOnEachGuard_andTheirGas() public forked {
        Holding memory h = holdings[1];
        (address holder, address acct) = _account(h.id);
        vm.deal(acct, acct.balance + 0.1 ether);
        UniswapAdapter.Params memory p = abi.decode(h.buy, (UniswapAdapter.Params));
        p.amountIn = 0.001 ether;
        p.minOut = 1;
        bytes memory buy = abi.encode(p);
        vm.prank(holder);
        OLD.configure(acct, SpinBotGuard.Limits(0.05 ether, 1 ether, uint64(block.timestamp + 30 days)));

        uint256 snapshot = vm.snapshotState();
        uint256 held = IERC20(h.token).balanceOf(acct);
        vm.prank(operator);
        uint256 g = gasleft();
        OLD.trade(acct, IVenueAdapter(h.venue), buy);
        uint256 buyOld = g - gasleft();
        p.buy = false;
        p.amountIn = IERC20(h.token).balanceOf(acct) - held;
        bytes memory sellParams = abi.encode(p);
        vm.prank(operator);
        g = gasleft();
        OLD.trade(acct, IVenueAdapter(h.venue), sellParams);
        uint256 sellOld = g - gasleft();
        vm.revertToState(snapshot);

        _move(holder, acct);
        SpinBotGuardV2.Trade memory t = _trade(acct, h.venue, buy);
        vm.prank(operator);
        g = gasleft();
        guard.trade(t);
        uint256 buyFirst = g - gasleft();
        // A second buy: the account has moved and its route is read in.
        vm.prank(operator);
        g = gasleft();
        guard.trade(t);
        uint256 buyNew = g - gasleft();
        p.amountIn = IERC20(h.token).balanceOf(acct) - held;
        t = _trade(acct, h.venue, abi.encode(p));
        vm.prank(operator);
        g = gasleft();
        guard.trade(t);
        uint256 sellNew = g - gasleft();
        assertEq(IERC20(h.token).balanceOf(acct), held, "what the two buys bought is sold");

        emit log_named_uint("buy, deployed guard (gas)", buyOld);
        emit log_named_uint("buy, new guard, the account's first trade (gas)", buyFirst);
        emit log_named_uint("buy, new guard (gas)", buyNew);
        emit log_named_uint("sell, deployed guard (gas)", sellOld);
        emit log_named_uint("sell, new guard (gas)", sellNew);
    }
}
