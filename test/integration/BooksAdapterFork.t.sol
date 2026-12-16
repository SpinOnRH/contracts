// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC6551Registry} from "../../src/bots/SpinBotGuard.sol";
import {SpinBotGuardV2 as SpinBotGuard, IGuardState} from "../../src/bots/SpinBotGuardV2.sol";
import {
    BooksAdapter,
    IBooksFactory,
    IBooksPad,
    IBooksSettler,
    IBooksV3Factory
} from "../../src/bots/adapters/BooksAdapter.sol";
import {UniswapAdapter} from "../../src/bots/adapters/UniswapAdapter.sol";
import {Routes} from "../../src/bots/Routes.sol";
import {IERC20} from "../../src/interfaces/IERC20.sol";
import {Spinners} from "../../src/collection/Spinners.sol";

interface ITokenboundPermissionsBooks {
    function setPermissions(address[] calldata callers, bool[] calldata permissions) external;
}

interface IRegistryCreateAccountBooksAdapter {
    function createAccount(
        address implementation,
        bytes32 salt,
        uint256 chainId,
        address tokenContract,
        uint256 tokenId
    ) external returns (address);
}

/// The factory's own type, field for field.
struct BookOpenParams {
    string name;
    string symbol;
    address[] traders;
    uint32 durationSecs;
    uint8 lpFeeMode;
    uint64 startMcapUsd8;
    uint64 gradMcapUsd8;
    uint16 startTaxBps;
    uint16 taxDecayPerMinBps;
    uint32 windowSecs;
    bool buysOnly;
    uint32 bondAfterSecs;
    bool guaranteedBond;
    address quote;
    uint8 venue;
    address hook;
}

struct BookQuote {
    address adapter;
    address tokenIn;
    address tokenOut;
    uint256 amountIn;
    uint256 minOut;
    bytes route;
    uint256 deadline;
    uint256 salt;
    bytes signature;
}

interface IBooksFactoryOpen {
    function openBook(BookOpenParams calldata p) external returns (uint256 bookId, address bookToken, address tba);
    function nextBookId() external view returns (uint256);
    function unlockAt(uint256 id) external view returns (uint256);
}

interface IBooksPadTest {
    function arm(uint256 bookId) external;
    function buyEth(uint256 bookId, uint256 minTokensOut, address recipient) external payable returns (uint256);
    function graduate(uint256 bookId) external;
    function bond(uint256 bookId) external;
    function timingOf(uint256 bookId) external view returns (uint64, uint64, uint64 deadline, bool);
    function saleOf(uint256 bookId)
        external
        view
        returns (uint256 raised, uint256 raiseTarget, uint256 room, uint256 sold, uint256 vaultTax);
    function claimable(address account, address token) external view returns (uint256);
    function claimFor(address account, address token) external returns (uint256);
}

interface IBooksSettlerTest {
    function liquidate(uint256 bookId, BookQuote[] calldata quotes) external;
}

/**
 * BooksAdapter on a fork of Robinhood Chain, against the Trader Book deployment that opens new
 * Books (factory 0xa2f8…c01f, the pad that sells at one price), through the second guard. A plain
 * wallet opens a Book and is its trader; a Spinner's account, through the guard, buys in the
 * raise, sells a part back, swaps in the Book's pool once it is bonded, and redeems once the Book
 * is settled.
 *
 *   RPC_URL=<rpc> forge test --match-contract BooksAdapterFork -vv
 */
contract BooksAdapterFork is Test {
    IERC6551Registry constant REGISTRY = IERC6551Registry(0x000000006551c19487814612e58FE06813775758);
    address constant ACCOUNT_V3 = 0x41C8f39463A868d3A88af00cd0fe7102F30E44eC;
    uint256 constant PINNED_BLOCK = 139_481_000;

    address constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address constant FACTORY = 0xa2f8a664ff3cB5c6117fD7005Ac243DB86B4c01f;
    /// The UniswapAdapter live on the guard (deployments/4663.json).
    address constant UNISWAP_ADAPTER = 0x0252A0bE4196fdF25721D954a093FBF0c60aabF3;
    /// The Uniswap V3 factory of the router's pools, and the fee of a Book's pool.
    address constant V3_FACTORY = 0x1f7d7550B1b028f7571E69A784071F0205FD2EfA;
    uint24 constant BOOK_POOL_FEE = 10_000;
    /// The Uniswap V4 pool manager.
    address constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    /// A base pair the factory lists beside wrapped ETH.
    address constant STONKBROKER = 0xe934e36A439C94017B64a3FecE66AF12099aBF50;

    SpinBotGuard guard;
    BooksAdapter books;
    address account;
    address admin = makeAddr("admin");
    address treasury = makeAddr("treasury");
    address operator = makeAddr("operator");
    address holder = makeAddr("holder");
    address dev = makeAddr("dev");
    address other = makeAddr("other");
    IBooksPadTest pad;
    IBooksSettler settler;

    function setUp() public {
        string memory rpc = vm.envOr("RPC_URL", string(""));
        if (bytes(rpc).length == 0) return; // every test below skips
        vm.createSelectFork(rpc, PINNED_BLOCK);
        vm.etch(0x000000000000000000000000000000000000006C, "");

        Spinners spinners = new Spinners(
            "Spinners", "SPIN", 7777, admin, payable(treasury), 500, "ipfs://art/", address(REGISTRY), ACCOUNT_V3
        );
        vm.prank(admin);
        spinners.setMintOpen(true);
        vm.startPrank(holder);
        spinners.mint(1);
        spinners.activate(1);
        vm.stopPrank();
        account = IRegistryCreateAccountBooksAdapter(address(REGISTRY))
            .createAccount(ACCOUNT_V3, bytes32(0), block.chainid, address(spinners), 1);
        vm.deal(account, 5 ether);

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
        books = new BooksAdapter(
            IBooksFactory(FACTORY),
            UniswapAdapter(payable(UNISWAP_ADAPTER)),
            IBooksV3Factory(V3_FACTORY),
            POOL_MANAGER,
            admin
        );
        vm.startPrank(admin);
        guard.setOperator(operator, true);
        guard.addVenue(address(books));
        vm.stopPrank();

        vm.startPrank(holder);
        address[] memory callers = new address[](1);
        callers[0] = address(guard);
        bool[] memory perms = new bool[](1);
        perms[0] = true;
        ITokenboundPermissionsBooks(account).setPermissions(callers, perms);
        guard.configure(account, SpinBotGuard.Limits(2 ether, 5 ether, uint64(block.timestamp + 400 days)));
        vm.stopPrank();

        pad = IBooksPadTest(IBooksFactory(FACTORY).pad());
        settler = IBooksSettler(IBooksFactory(FACTORY).settler());
        vm.deal(dev, 10 ether);
        vm.deal(other, 10 ether);
    }

    modifier forked() {
        if (address(guard) == address(0)) {
            emit log("skipped: set RPC_URL to run the fork tests");
            return;
        }
        _;
    }

    function _open(address quote) internal returns (uint256 bookId, address token) {
        return _open(quote, 0);
    }

    /// A Book opened and armed by `dev`, its only trader, with the pad's defaults; in `quote` (zero: wrapped ETH), with its liquidity on `venue`.
    function _open(address quote, uint8 venue) internal returns (uint256 bookId, address token) {
        bookId = IBooksFactoryOpen(FACTORY).nextBookId();
        address[] memory traders = new address[](1);
        traders[0] = dev;
        BookOpenParams memory p;
        p.name = "Test Book";
        p.symbol = "TEST";
        p.traders = traders;
        p.durationSecs = 7 days;
        p.quote = quote;
        p.venue = venue;
        vm.startPrank(dev, dev);
        IBooksFactoryOpen(FACTORY).openBook(p);
        pad.arm(bookId);
        vm.stopPrank();
        (token,,) = IBooksFactory(FACTORY).bookOf(bookId);
        // Past the time the raise's tax falls to its floor.
        vm.warp(block.timestamp + 100 minutes);
    }

    function _params(uint8 action, uint256 bookId, bool buy, uint256 amountIn, uint256 minOut)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encode(BooksAdapter.Params(action, bookId, buy, amountIn, minOut));
    }

    function _trade(bytes memory params) internal returns (int256) {
        vm.prank(operator, operator);
        return guard.trade(SpinBotGuard.Trade(account, books, params, 0, 0, ""));
    }

    /// The same trade, refused with `err`.
    function _refused(bytes memory params, bytes4 err) internal {
        vm.prank(operator, operator);
        vm.expectRevert(err);
        guard.trade(SpinBotGuard.Trade(account, books, params, 0, 0, ""));
    }

    function _settle(uint256 bookId) internal {
        vm.warp(IBooksFactoryOpen(FACTORY).unlockAt(bookId));
        vm.prank(dev, dev);
        IBooksSettlerTest(address(settler)).liquidate(bookId, new BookQuote[](0));
    }

    function _bond(uint256 bookId) internal {
        (,, uint64 deadline,) = pad.timingOf(bookId);
        vm.warp(deadline);
        vm.prank(other, other);
        pad.graduate(bookId);
        if (IBooksFactory(FACTORY).bondedAt(bookId) == 0) {
            vm.prank(other, other);
            pad.bond(bookId);
        }
    }

    function test_buy_sell_back_swap_and_redeem_a_books_token_through_the_guard() public forked {
        (uint256 bookId, address token) = _open(address(0));
        bytes32 route = Routes.book(FACTORY, bookId);

        // ── The raise: a buy, then a part sold back ──
        uint256 ethBefore = account.balance;
        int256 delta = _trade(_params(books.BUY(), bookId, false, 1 ether, 1));
        uint256 bought = IERC20(token).balanceOf(account);
        assertEq(delta, -1 ether);
        assertGt(bought, 0);
        assertEq(guard.credit(account, token, route), bought, "credited to the Book's route");
        assertEq(ethBefore - account.balance, 1 ether + 0.005 ether, "the ETH and the guard's fee");

        delta = _trade(_params(books.SELL_BACK(), bookId, false, bought / 4, 1));
        assertGt(delta, 0);
        assertEq(IERC20(token).allowance(account, address(pad)), 0, "no approval is left");
        assertEq(guard.credit(account, token, route), bought - bought / 4);

        // Another buyer, so the raise is not this account's alone.
        vm.prank(other, other);
        pad.buyEth{value: 3 ether}(bookId, 1, other);

        // A swap in the Book's pool is refused before the bond.
        _refused(_params(2, bookId, false, bought / 4, 1), BooksAdapter.NotBonded.selector);

        // ── Bonded: a sale and a buy in the Book's own pool, on the same route ──
        _bond(bookId);
        assertEq(
            IBooksFactory(FACTORY).lockedPool(bookId),
            IBooksV3Factory(V3_FACTORY).getPool(token, WETH, BOOK_POOL_FEE),
            "the Book's pool is the V3 factory's pool of the token and wrapped ETH"
        );
        uint256 held = IERC20(token).balanceOf(account);
        delta = _trade(_params(books.SWAP(), bookId, false, held / 3, 1));
        assertGt(delta, 0, "a sale in the pool brings ETH");
        assertEq(IERC20(token).balanceOf(account), held - held / 3);
        emit log_named_decimal_uint("ETH for a third of the tokens, in the pool", uint256(delta), 18);

        uint256 before = IERC20(token).balanceOf(account);
        delta = _trade(_params(books.SWAP(), bookId, true, 0.1 ether, 1));
        assertEq(delta, -0.1 ether);
        uint256 gained = IERC20(token).balanceOf(account) - before;
        assertGt(gained, 0, "a buy in the pool brings tokens");
        assertEq(guard.credit(account, token, route), before + gained, "the pool's tokens are on the same route");

        // ── Settled: the redemption pays wrapped ETH, unwrapped in the same trade ──
        uint256 all = IERC20(token).balanceOf(account);
        // Refused before the Book is settled: nothing to pay.
        _refused(_params(3, bookId, false, all, 1), BooksAdapter.BelowMinOut.selector);

        _settle(bookId);

        // Settled: the pool's locked liquidity is released, and a swap in it is refused both ways.
        _refused(_params(2, bookId, false, all, 1), BooksAdapter.BookSettled.selector);
        _refused(_params(2, bookId, true, 0.1 ether, 1), BooksAdapter.BookSettled.selector);

        // Wrapped ETH the account holds already is not unwrapped by a redemption.
        deal(WETH, account, 0.3 ether);

        // A part first, at exactly what it pays; one wei more is refused.
        uint256 part = all / 3;
        uint256 pays = (settler.holderPotOf(bookId) * part) / settler.circulatingOf(bookId);
        _refused(_params(3, bookId, false, part, pays + 1), BooksAdapter.BelowMinOut.selector);
        ethBefore = account.balance;
        delta = _trade(_params(books.REDEEM(), bookId, false, part, pays));
        assertEq(uint256(delta), pays, "the redemption pays the share of the pot");
        assertEq(account.balance - ethBefore, pays - (pays * 50) / 10_000, "less the guard's fee");
        assertEq(guard.credit(account, token, route), all - part);

        // The other holder redeems for itself; then the rest, as the last redeemer.
        uint256 theirs = IERC20(token).balanceOf(other);
        vm.startPrank(other, other);
        IERC20(token).approve(address(settler), theirs);
        settler.redeem(bookId, theirs);
        vm.stopPrank();
        uint256 rest = all - part;
        _refused(_params(3, bookId, false, rest, 100 ether), BooksAdapter.BelowMinOut.selector);
        delta = _trade(_params(books.REDEEM(), bookId, false, rest, 1));
        assertGt(delta, 0);
        assertEq(IERC20(token).balanceOf(account), 0);
        assertEq(IERC20(WETH).balanceOf(account), 0.3 ether, "the account's own wrapped ETH is as it was");
        assertEq(IERC20(token).allowance(account, address(settler)), 0, "no approval is left");
        assertEq(guard.credit(account, token, route), 0);
        emit log_named_decimal_uint("ETH from the redemption", uint256(delta) + pays, 18);
    }

    function test_tokens_with_no_credit_on_the_books_route_are_not_sold_swapped_or_redeemed() public forked {
        (uint256 bookId, address token) = _open(address(0));
        // Another buyer sends its tokens to the account: they have no credit on the Book's route.
        vm.startPrank(other, other);
        uint256 sent = pad.buyEth{value: 2 ether}(bookId, 1, other);
        IERC20(token).transfer(account, sent);
        vm.stopPrank();
        assertEq(guard.credit(account, token, Routes.book(FACTORY, bookId)), 0);
        _refused(_params(1, bookId, false, sent / 2, 1), SpinBotGuard.NoCredit.selector);

        // Its own buy is credited, and only that much leaves.
        _trade(_params(books.BUY(), bookId, false, 0.5 ether, 1));
        uint256 own = IERC20(token).balanceOf(account) - sent;
        _refused(_params(1, bookId, false, own + 1, 1), SpinBotGuard.NoCredit.selector);

        _bond(bookId);
        _refused(_params(2, bookId, false, own + 1, 1), SpinBotGuard.NoCredit.selector);
        _settle(bookId);
        _refused(_params(3, bookId, false, own + 1, 1), SpinBotGuard.NoCredit.selector);
        _trade(_params(books.REDEEM(), bookId, false, own, 1));
        assertEq(IERC20(token).balanceOf(account), sent, "the tokens with no credit stay");

        // Each Book has a route of its own.
        assertTrue(Routes.book(FACTORY, bookId + 1) != Routes.book(FACTORY, bookId));
    }

    function test_with_zero_limits_the_exits_run_and_the_buys_are_refused() public forked {
        (uint256 bookId, address token) = _open(address(0));
        _trade(_params(books.BUY(), bookId, false, 1 ether, 1));
        uint256 bought = IERC20(token).balanceOf(account);
        vm.prank(other, other);
        pad.buyEth{value: 3 ether}(bookId, 1, other);

        vm.prank(holder);
        guard.configure(account, SpinBotGuard.Limits(0, 0, uint64(block.timestamp + 400 days)));

        _refused(_params(0, bookId, false, 0.1 ether, 1), SpinBotGuard.NotEnabled.selector);
        assertGt(_trade(_params(books.SELL_BACK(), bookId, false, bought / 4, 1)), 0, "a sale back runs");

        _bond(bookId);
        _refused(_params(2, bookId, true, 0.1 ether, 1), SpinBotGuard.NotEnabled.selector);
        assertGt(_trade(_params(books.SWAP(), bookId, false, bought / 4, 1)), 0, "a sale in the pool runs");

        _settle(bookId);
        uint256 rest = IERC20(token).balanceOf(account);
        assertGt(_trade(_params(books.REDEEM(), bookId, false, rest, 1)), 0, "a redemption runs");
        assertEq(IERC20(token).balanceOf(account), 0);
    }

    function test_a_buy_above_the_raises_room_gets_the_rest_back_as_eth() public forked {
        (uint256 bookId, address token) = _open(address(0));
        (,, uint256 room,,) = pad.saleOf(bookId);
        assertGt(room, 0);
        uint256 amountIn = room + 2 ether;
        vm.deal(account, amountIn + 1 ether);
        vm.prank(holder);
        guard.configure(
            account,
            SpinBotGuard.Limits(uint128(2 * amountIn), uint128(2 * amountIn), uint64(block.timestamp + 400 days))
        );

        uint256 ethBefore = account.balance;
        int256 delta = _trade(_params(books.BUY(), bookId, false, amountIn, 1));
        uint256 spent = ethBefore - account.balance;
        (,, uint256 roomAfter,,) = pad.saleOf(bookId);
        assertEq(roomAfter, 0, "the raise is full");
        assertLt(uint256(-delta), amountIn, "the trade counts what stayed in the raise, not what came back");
        assertLt(spent, amountIn, "the rest came back");
        assertEq(IERC20(WETH).balanceOf(account), 0, "as ETH, not wrapped");
        uint256 bought = IERC20(token).balanceOf(account);
        assertEq(guard.credit(account, token, Routes.book(FACTORY, bookId)), bought);
        emit log_named_decimal_uint("the raise's room", room, 18);
        emit log_named_decimal_uint("ETH spent with the guard's fee", spent, 18);

        // What the pad credits the account for a bond its buy ran is not claimed by the adapter: anyone can send it on, wrapped.
        uint256 owed = pad.claimable(account, WETH);
        emit log_named_decimal_uint("owed to the account by the pad", owed, 18);
        if (owed > 0) {
            vm.prank(other);
            pad.claimFor(account, WETH);
            assertEq(IERC20(WETH).balanceOf(account), owed);
        }
    }

    function test_a_book_locked_on_uniswap_v4_swaps_in_its_own_pool_both_ways_and_redeems() public forked {
        (uint256 bookId, address token) = _open(address(0), 1);
        bytes32 route = Routes.book(FACTORY, bookId);
        _trade(_params(books.BUY(), bookId, false, 1 ether, 1));
        vm.prank(other, other);
        pad.buyEth{value: 3 ether}(bookId, 1, other);
        _bond(bookId);
        assertEq(IBooksFactory(FACTORY).lockedPool(bookId), POOL_MANAGER, "locked in the V4 pool manager");
        assertEq(IBooksFactory(FACTORY).lockerOf(bookId), IBooksPad(address(pad)).lockerV4());

        // A sale: tokens for ETH, at least the minimum; no approval and no wrapped ETH is left.
        uint256 held = IERC20(token).balanceOf(account);
        uint256 ethBefore = account.balance;
        int256 delta = _trade(_params(books.SWAP(), bookId, false, held / 3, 1));
        assertGt(delta, 0, "a sale in the V4 pool brings ETH");
        assertEq(account.balance - ethBefore, uint256(delta) - (uint256(delta) * 50) / 10_000, "less the guard's fee");
        assertEq(IERC20(token).balanceOf(account), held - held / 3);
        assertEq(IERC20(token).allowance(account, books.permit2()), 0, "no approval is left");
        assertEq(IERC20(WETH).balanceOf(account), 0);
        assertEq(guard.credit(account, token, route), held - held / 3);
        emit log_named_decimal_uint("ETH for a third of the tokens, in the V4 pool", uint256(delta), 18);
        // A minimum above what the pool pays is refused by the router.
        vm.prank(operator, operator);
        vm.expectRevert();
        guard.trade(SpinBotGuard.Trade(account, books, _params(2, bookId, false, held / 3, 100 ether), 0, 0, ""));

        // A buy: ETH for tokens, credited on the Book's route; nothing stays in the router.
        uint256 before = IERC20(token).balanceOf(account);
        delta = _trade(_params(books.SWAP(), bookId, true, 0.1 ether, 1));
        assertEq(delta, -0.1 ether);
        uint256 gained = IERC20(token).balanceOf(account) - before;
        assertGt(gained, 0, "a buy in the V4 pool brings tokens");
        assertEq(guard.credit(account, token, route), before + gained);
        assertEq(IERC20(WETH).balanceOf(books.router()), 0);
        assertEq(IERC20(token).balanceOf(books.router()), 0);
        vm.prank(operator, operator);
        vm.expectRevert();
        guard.trade(
            SpinBotGuard.Trade(account, books, _params(2, bookId, true, 0.1 ether, type(uint128).max), 0, 0, "")
        );
        _refused(
            _params(2, bookId, true, 0.1 ether, uint256(type(uint128).max) + 1), BooksAdapter.AmountTooLarge.selector
        );

        // An account that allows Permit2 the whole supply keeps that allowance over a sale.
        address permit2 = books.permit2();
        vm.prank(account);
        IERC20(token).approve(permit2, type(uint256).max);
        _trade(_params(books.SWAP(), bookId, false, gained, 1));
        assertEq(IERC20(token).allowance(account, permit2), type(uint256).max);

        _settle(bookId);
        held = IERC20(token).balanceOf(account);
        _refused(_params(2, bookId, false, held, 1), BooksAdapter.BookSettled.selector);
        assertGt(_trade(_params(books.REDEEM(), bookId, false, held, 1)), 0);
        assertEq(IERC20(token).balanceOf(account), 0);
    }

    function test_a_book_in_another_pair_an_unknown_action_and_an_unknown_book_are_refused() public forked {
        (uint256 bookId,) = _open(STONKBROKER);
        for (uint8 action = 0; action < 4; action++) {
            _refused(_params(action, bookId, false, 0.1 ether, 1), BooksAdapter.NotEthBook.selector);
        }

        (uint256 ethBook,) = _open(address(0));
        _refused(_params(9, ethBook, false, 0.1 ether, 1), BooksAdapter.UnknownAction.selector);

        // The factory's own error for an id it does not know.
        _refused(_params(0, ethBook + 1000, false, 0.1 ether, 1), bytes4(keccak256("UnknownBook()")));

        // Not a venue of the guard: no trade.
        BooksAdapter second = new BooksAdapter(
            IBooksFactory(FACTORY),
            UniswapAdapter(payable(UNISWAP_ADAPTER)),
            IBooksV3Factory(V3_FACTORY),
            POOL_MANAGER,
            admin
        );
        vm.prank(operator, operator);
        vm.expectRevert(SpinBotGuard.NotVenue.selector);
        guard.trade(SpinBotGuard.Trade(account, second, _params(0, ethBook, false, 0.1 ether, 1), 0, 0, ""));
    }

    function test_the_constructor_reads_the_factorys_wrapped_eth_and_refuses_another_adapters() public forked {
        assertEq(books.weth(), WETH);
        assertEq(address(books.v3Factory()), V3_FACTORY);
        assertEq(books.poolManager(), POOL_MANAGER);
        assertEq(books.router(), UniswapAdapter(payable(UNISWAP_ADAPTER)).router());
        assertEq(books.permit2(), UniswapAdapter(payable(UNISWAP_ADAPTER)).permit2());
        vm.mockCall(UNISWAP_ADAPTER, abi.encodeWithSignature("weth()"), abi.encode(STONKBROKER));
        vm.expectRevert(BooksAdapter.WethMismatch.selector);
        new BooksAdapter(
            IBooksFactory(FACTORY),
            UniswapAdapter(payable(UNISWAP_ADAPTER)),
            IBooksV3Factory(V3_FACTORY),
            POOL_MANAGER,
            admin
        );
    }

    function test_only_the_admin_sets_the_treasury_and_withdraws_to_it() public forked {
        vm.deal(address(books), 1 ether);
        vm.expectRevert(BooksAdapter.NotAdmin.selector);
        books.setTreasury(payable(other));
        vm.prank(admin);
        vm.expectRevert(BooksAdapter.NoTreasury.selector);
        books.withdrawEth(1 ether);
        vm.prank(admin);
        books.setTreasury(payable(treasury));
        vm.expectRevert(BooksAdapter.NotAdmin.selector);
        books.withdrawEth(1 ether);
        vm.prank(admin);
        books.withdrawEth(1 ether);
        assertEq(treasury.balance, 1 ether);

        deal(WETH, address(books), 2 ether);
        vm.expectRevert(BooksAdapter.NotAdmin.selector);
        books.withdrawToken(WETH, 2 ether);
        vm.prank(admin);
        books.withdrawToken(WETH, 2 ether);
        assertEq(IERC20(WETH).balanceOf(treasury), 2 ether);

        // The admin hands over; the earlier admin has no power left.
        vm.expectRevert(BooksAdapter.NotAdmin.selector);
        books.setAdmin(other);
        vm.prank(admin);
        books.setAdmin(other);
        vm.prank(admin);
        vm.expectRevert(BooksAdapter.NotAdmin.selector);
        books.setTreasury(payable(other));
    }
}
