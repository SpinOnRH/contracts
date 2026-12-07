// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    SpinAtlasAccount,
    ISwapRouter02,
    IOFT,
    IAtlasSpokePool,
    IERC6551RegistryAtlas,
    IPriceFeed
} from "../../src/atlas/SpinAtlasAccount.sol";
import {SpinAtlasFactory} from "../../src/atlas/SpinAtlasFactory.sol";
import {AtlasAdapter} from "../../src/bots/adapters/AtlasAdapter.sol";
import {SpinBotGuard} from "../../src/bots/SpinBotGuard.sol";

interface IWrapped {
    function deposit() external payable;
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address) external view returns (uint256);
}

interface IOwnedAccount {
    function owner() external view returns (address);
}

/// The registrar's signature of a Spinner's ATLAS address, as the signer service gives it.
abstract contract AtlasRegistration is Test {
    function _sign(SpinAtlasFactory factory, uint256 key, uint256 tokenId, address atlas)
        internal
        view
        returns (bytes memory)
    {
        bytes32 digest = keccak256(
            abi.encodePacked("\x19Ethereum Signed Message:\n32", factory.atlasAddressMessage(tokenId, atlas))
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }
}

/// An operator that is a contract: two deposits for Spinner 12 in one transaction, and what each paid it back.
contract DepositTwice {
    receive() external payable {}

    function run(SpinAtlasFactory factory) external returns (uint256 first, uint256 second) {
        uint256 a = address(this).balance;
        factory.deposit(12, 0.01 ether, 1, 0.001 ether, "");
        first = address(this).balance - a;
        a = address(this).balance;
        factory.deposit(12, 0.01 ether, 1, 0.001 ether, "");
        second = address(this).balance - a;
    }
}

/**
 * The ATLAS accounts on an Arbitrum fork, against the real Uniswap router, USDT0's OFT, Across's
 * SpokePool and Chainlink's ETH / USD feed. The way in sends exactly the transfer LayerZero's Value
 * Transfer API built for the builder wallet's deposit of 30 November (its options and compose
 * message, decoded), to the recipient the factory holds. Skipped without an RPC:
 *
 *   ARBITRUM_RPC_URL=https://arb1.arbitrum.io/rpc forge test --match-contract AtlasArbitrumFork -vv
 */
contract AtlasArbitrumForkTest is AtlasRegistration {
    address constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    IERC20 constant USDT0 = IERC20(0xFd086bC7CD5C481DCC9C85ebE478A1C0b69FCbb9);
    IOFT constant OFT = IOFT(0x14E4A1B13bf7F943c8ff7C51fb60FA964A298D92);
    ISwapRouter02 constant ROUTER = ISwapRouter02(0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45);
    IAtlasSpokePool constant SPOKE = IAtlasSpokePool(0xe35e9842fceaCA96570B734083f4a58e8F7C5f2A);
    IPriceFeed constant ETH_USD = IPriceFeed(0x639Fe6ab55C921f74e7fac1ee960C0B6293ba612);
    uint256 constant HOME_CHAIN = 4663;
    address constant HOME_WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    IERC6551RegistryAtlas constant REGISTRY = IERC6551RegistryAtlas(0x000000006551c19487814612e58FE06813775758);
    address constant ACCOUNT_V3 = 0x41C8f39463A868d3A88af00cd0fe7102F30E44eC;
    address constant SPINNERS = 0xcdbCe79E9a7C6815E7E2926F410A92ab666FDFB5;
    /// Spinner 12's token-bound account on Robinhood Chain (live since 31 October).
    address constant SPINNER_12_ACCOUNT = 0x0B97bE2c45d0358a1e94205AA1171CE4A748ab1B;

    /// From the builder wallet's deposit (tx 0x489456a5…a28a, 30 November).
    uint32 constant ATLAS_EID = 33002;
    bytes32 constant COMPOSER = bytes32(uint256(uint160(0x1Dc5d76fF5e53004A9e9e4Cc2b74e45E8929C5eB)));
    uint32 constant ATLAS_CHAIN = 33003;
    bytes constant OPTIONS =
        hex"00030100110100000000000000000000000000030d4001001303000000000000000000000000000003920060";

    SpinAtlasFactory factory;
    SpinAtlasAccount account;
    address operator = makeAddr("spin operator for the atlas fork test");
    address payable treasury = payable(makeAddr("spin treasury for the atlas fork test"));
    uint256 registrarKey = 0x5E61A7A7;
    uint256 atlasKey = 0xA71A5A71A5;
    address atlasAddress = vm.addr(0xA71A5A71A5);
    bool on;

    function setUp() public {
        string memory rpc = vm.envOr("ARBITRUM_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return; // every test below skips
        vm.createSelectFork(rpc);
        on = true;
        SpinAtlasAccount implementation = new SpinAtlasAccount(
            WETH, USDT0, OFT, ROUTER, SPOKE, ETH_USD, HOME_CHAIN, HOME_WETH, REGISTRY, ACCOUNT_V3, SPINNERS
        );
        factory = new SpinAtlasFactory(address(implementation), ATLAS_EID, COMPOSER, ATLAS_CHAIN, OPTIONS, 500);
        factory.setOperator(operator, true);
        factory.setTreasury(treasury);
        factory.setRegistrar(vm.addr(registrarKey));
        account = SpinAtlasAccount(payable(factory.create(12)));
    }

    function _register() internal {
        // Anyone sends it: the registrar's signature is what counts.
        bytes memory sig = _sign(factory, registrarKey, 12, atlasAddress);
        vm.prank(makeAddr("anyone"));
        factory.setAtlasAddress(12, atlasAddress, sig);
    }

    /// Chainlink's answer, moved by `bps` (10_000: as it is), `age` seconds old.
    function _mockPrice(uint256 bps, uint256 age) internal {
        vm.clearMockedCalls();
        (, int256 answer,,,) = ETH_USD.latestRoundData();
        vm.mockCall(
            address(ETH_USD),
            abi.encodeCall(IPriceFeed.latestRoundData, ()),
            abi.encode(
                uint80(1), (answer * int256(bps)) / 10_000, block.timestamp - age, block.timestamp - age, uint80(1)
            )
        );
    }

    function test_anAtlasAddressIsSetOnce_byTheRegistrarsSignatureOnly() public {
        if (!on) return;
        // Not the address's own key (anyone could register their own address), not an operator's, not for another id.
        bytes memory own = _sign(factory, atlasKey, 12, atlasAddress);
        vm.expectRevert(SpinAtlasFactory.BadSignature.selector);
        factory.setAtlasAddress(12, atlasAddress, own);
        bytes memory otherId = _sign(factory, registrarKey, 13, atlasAddress);
        vm.prank(operator);
        vm.expectRevert(SpinAtlasFactory.BadSignature.selector);
        factory.setAtlasAddress(12, atlasAddress, otherId);
        vm.expectRevert(SpinAtlasFactory.BadSignature.selector);
        factory.setAtlasAddress(12, atlasAddress, hex"1234");
        vm.expectRevert(SpinAtlasFactory.ZeroAddress.selector);
        factory.setAtlasAddress(12, address(0), own);
        _register();
        assertEq(factory.atlasAddressOf(12), atlasAddress);
        // Once: not changed again, even by the registrar.
        address second = vm.addr(0xB0B5EC0);
        bytes memory again = _sign(factory, registrarKey, 12, second);
        vm.expectRevert(SpinAtlasFactory.AtlasAddressIsSet.selector);
        factory.setAtlasAddress(12, second, again);
        // With no registrar, nothing is set: a zero signer is not the registrar.
        factory.setRegistrar(address(0));
        bytes memory sig13 = _sign(factory, registrarKey, 13, second);
        vm.expectRevert(SpinAtlasFactory.BadSignature.selector);
        factory.setAtlasAddress(13, second, sig13);
    }

    function test_theTransferIsTheApisOwn_toTheAddressTheFactoryHolds() public {
        if (!on) return;
        vm.expectRevert(SpinAtlasAccount.NoAtlasAddress.selector);
        account.atlasSendParam(1e6);
        // The builder's own deposit, rebuilt for this recipient: the same fields, byte for byte.
        _register();
        IOFT.SendParam memory p = account.atlasSendParam(1e6);
        assertEq(p.dstEid, ATLAS_EID);
        assertEq(p.to, COMPOSER);
        assertEq(p.amountLD, 1e6);
        assertEq(p.minAmountLD, 1e6);
        assertEq(p.extraOptions, OPTIONS);
        assertEq(
            p.composeMsg,
            bytes.concat(
                hex"00000000000000000000000000000000000000000000000000000000000080eb00000000000000000000000000000000000000000000000000000000000000400000000000000000000000000000000000000000000000000000000000000014",
                abi.encodePacked(atlasAddress, bytes12(0))
            )
        );
        assertEq(p.oftCmd, "");
    }

    function test_deposit_unwrapsWhatAcrossPaid_swapsAtTheMarket_andSendsAllTheUsdt0ToAtlas() public {
        if (!on) return;
        _register();
        vm.txGasPrice(0.02 gwei);
        // Across pays a contract in WETH.
        deal(WETH, address(account), 0.05 ether);
        uint256 supply = USDT0.totalSupply();
        uint256 floor = account.minUsdt0For(0.04 ether);
        vm.recordLogs();
        vm.prank(operator);
        uint256 operatorBefore = operator.balance;
        (uint256 sent, uint256 lzFee) = factory.deposit(12, 0.04 ether, 1, 0.001 ether, "");
        // The swap is at the market: at least Chainlink's price less 1%, and not far above it.
        assertGe(sent, floor);
        assertLt(sent, (floor * 103) / 100);
        assertEq(USDT0.balanceOf(address(account)), 0);
        assertEq(IERC20(WETH).balanceOf(address(account)), 0);
        assertEq(supply - USDT0.totalSupply(), sent, "USDT0 left Arbitrum");
        assertGt(lzFee, 0);
        // The operator was paid back its gas: about 730,000 units at 0.02 gwei, from the account's other ETH.
        uint256 refund = operator.balance - operatorBefore;
        emit log_named_uint("a deposit's gas paid back to the operator, wei", refund);
        assertGt(refund, 500_000 * 0.02 gwei);
        assertLt(refund, 1_200_000 * 0.02 gwei);
        assertEq(address(account).balance, 0.01 ether - lzFee - refund);
        assertEq(USDT0.allowance(address(account), address(OFT)), 0);
        // The LayerZero packet carries the recipient.
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool seen;
        for (uint256 i; i < logs.length; i++) {
            if (_contains(logs[i].data, abi.encodePacked(atlasAddress))) seen = true;
        }
        assertTrue(seen, "the recipient is in the message");
    }

    function test_deposit_whatIsRefused() public {
        if (!on) return;
        _register();
        vm.deal(address(account), 0.05 ether);
        vm.expectRevert(SpinAtlasFactory.NotOperator.selector);
        factory.deposit(12, 0.04 ether, 1, 0.001 ether, "");
        vm.prank(operator);
        vm.expectRevert(SpinAtlasAccount.NotFactory.selector);
        account.deposit(0.04 ether, 1, 0.001 ether);
        vm.startPrank(operator);
        // Less than the least transfer: an operator call pays a gas fee, so each must move something.
        vm.expectRevert(SpinAtlasAccount.UnderMinimum.selector);
        factory.deposit(12, 0.001 ether, 1, 0.001 ether, "");
        // A LayerZero fee above what the operator allows.
        vm.expectRevert(SpinAtlasAccount.LzFeeTooHigh.selector);
        factory.deposit(12, 0.04 ether, 1, 1, "");
        // The caller's own minimum, above the market.
        vm.expectRevert();
        factory.deposit(12, 0.04 ether, 1_000e6, 0.001 ether, "");
        // A market 5% under Chainlink's price (a moved pool): the swap is refused whatever the caller asks.
        _mockPrice(10_500, 60);
        vm.expectRevert();
        factory.deposit(12, 0.04 ether, 1, 0.001 ether, "");
        // A price older than the factory takes.
        _mockPrice(10_000, 4 hours);
        vm.expectRevert(SpinAtlasAccount.StalePrice.selector);
        factory.deposit(12, 0.04 ether, 1, 0.001 ether, "");
        vm.stopPrank();
        assertEq(address(account).balance, 0.05 ether, "nothing left the account");
    }

    function test_sendHome_swapsToEthAndSendsItToTheSpinnersOwnAccount() public {
        if (!on) return;
        assertEq(account.homeAccount(), SPINNER_12_ACCOUNT, "the registry's address of Spinner 12's account");
        deal(address(USDT0), address(account), 100e6);
        uint256 floor = account.minEthFor(100e6);
        uint32 t = uint32(block.timestamp);
        vm.recordLogs();
        vm.txGasPrice(0.02 gwei);
        uint256 operatorBefore = operator.balance;
        vm.prank(operator);
        factory.sendHome(12, 100e6, 1, 0.02 ether, 0.01992 ether, address(0), t, t + 3600, 0);
        uint256 refund = operator.balance - operatorBefore;
        emit log_named_uint("a transfer home's gas paid back to the operator, wei", refund);
        assertGt(refund, 0);
        assertLt(refund, 2_000_000 * 0.02 gwei);
        assertEq(USDT0.balanceOf(address(account)), 0);
        // The swap's ETH less what went home and the gas stays for the next transfer; nothing goes to the treasury here.
        assertGe(address(account).balance + 0.02 ether + refund, floor);
        assertLt(address(account).balance + 0.02 ether + refund, (floor * 103) / 100);
        assertEq(treasury.balance, 0);
        // Across's deposit names Spinner 12's account on its home chain.
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool seen;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(SPOKE)) continue;
            if (_contains(logs[i].data, abi.encode(SPINNER_12_ACCOUNT))) seen = true;
            for (uint256 k; k < logs[i].topics.length; k++) {
                if (logs[i].topics[k] == bytes32(uint256(uint160(SPINNER_12_ACCOUNT)))) seen = true;
            }
        }
        assertTrue(seen, "Across's deposit names Spinner 12's account");
    }

    function test_sendHome_whatIsRefused() public {
        if (!on) return;
        deal(address(USDT0), address(account), 100e6);
        vm.deal(address(account), 0.01 ether);
        uint32 t = uint32(block.timestamp);
        vm.prank(operator);
        vm.expectRevert(SpinAtlasAccount.NotFactory.selector);
        account.sendHome(0, 0, 0.004 ether, 0.0039 ether, address(0), t, t + 3600, 0);
        vm.expectRevert(SpinAtlasFactory.NotOperator.selector);
        factory.sendHome(12, 0, 0, 0.004 ether, 0.0039 ether, address(0), t, t + 3600, 0);
        vm.startPrank(operator);
        vm.expectRevert(SpinAtlasAccount.OutputOverInput.selector);
        factory.sendHome(12, 0, 0, 0.004 ether, 0.0041 ether, address(0), t, t + 3600, 0);
        vm.expectRevert(SpinAtlasAccount.RelayFeeTooHigh.selector);
        factory.sendHome(12, 0, 0, 0.004 ether, 0.003 ether, address(0), t, t + 3600, 0);
        vm.expectRevert(SpinAtlasAccount.UnderMinimum.selector);
        factory.sendHome(12, 0, 0, 0.001 ether, 0.001 ether, address(0), t, t + 3600, 0);
        // The bound on the relay fee: 0.3% and 0.00003 ETH. And Across has at least 10 minutes to fill.
        vm.expectRevert(SpinAtlasAccount.RelayFeeTooHigh.selector);
        factory.sendHome(12, 0, 0, 0.008 ether, 0.00794 ether, address(0), t, t + 3600, 0);
        vm.expectRevert(SpinAtlasAccount.FillTooSoon.selector);
        factory.sendHome(12, 0, 0, 0.008 ether, 0.00795 ether, address(0), t, t + 60, 0);
        // A market 5% under Chainlink's price: the swap home is refused whatever the caller asks.
        _mockPrice(9_500, 60);
        vm.expectRevert();
        factory.sendHome(12, 100e6, 1, 0.004 ether, 0.0039 ether, address(0), t, t + 3600, 0);
        vm.stopPrank();
        assertEq(USDT0.balanceOf(address(account)), 100e6);
    }

    function test_idle_anyoneSendsEverythingHome_butNotThroughAMovedPool() public {
        if (!on) return;
        deal(address(USDT0), address(account), 5_000e6);
        vm.deal(address(account), 0.003 ether);
        // An unfilled Across transfer refunded as WETH goes home too.
        deal(WETH, address(account), 0.002 ether);
        vm.expectRevert(SpinAtlasAccount.NotIdle.selector);
        account.sendHomeWhenIdle();
        // The admin cannot withdraw the Spinner's ETH, WETH or USDT0.
        vm.expectRevert(SpinAtlasAccount.Stays.selector);
        account.withdrawEth(1);
        vm.expectRevert(SpinAtlasAccount.Stays.selector);
        account.withdrawToken(WETH, 1);
        vm.expectRevert(SpinAtlasAccount.Stays.selector);
        account.withdrawToken(address(USDT0), 1);

        vm.warp(block.timestamp + 7 days);
        // The feed on the fork does not move with the warp: its price is now.
        _mockPrice(10_000, 60);
        // A caller who first moves the pool against the account (5 million USDT0 for ETH) gets no swap.
        address attacker = makeAddr("attacker");
        uint256 snapshot = vm.snapshotState();
        deal(address(USDT0), attacker, 5_000_000e6);
        vm.startPrank(attacker);
        (bool approved,) = address(USDT0).call(abi.encodeWithSignature("approve(address,uint256)", ROUTER, 5_000_000e6));
        assertTrue(approved);
        ROUTER.exactInputSingle(
            ISwapRouter02.ExactInputSingleParams(address(USDT0), WETH, 500, attacker, 5_000_000e6, 0, 0)
        );
        account.sendHomeWhenIdle();
        vm.stopPrank();
        // The swap was not made at the moved price: the USDT0 waits for a later call, and the ETH went home.
        assertEq(USDT0.balanceOf(address(account)), 5_000e6);
        assertEq(address(account).balance, 0);
        vm.revertToState(snapshot);

        // At the market, anyone sends it all home.
        uint256 floor = account.minEthFor(5_000e6) + 0.005 ether;
        vm.recordLogs();
        vm.prank(makeAddr("anyone"));
        account.sendHomeWhenIdle();
        assertEq(USDT0.balanceOf(address(account)), 0);
        assertEq(IERC20(WETH).balanceOf(address(account)), 0);
        assertEq(address(account).balance, 0);
        // What Across took is all of it, and at least the price's floor.
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 input;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(account) && logs[i].topics[0] == SpinAtlasAccount.SentHome.selector) {
                (, input,) = abi.decode(logs[i].data, (uint256, uint256, uint256));
            }
        }
        assertGe(input, floor);
    }

    function test_aDepositCreatesTheAccountAndRegistersIt_andAllIsPaidBack() public {
        if (!on) return;
        // Spinner 13 has no account and no ATLAS address yet; ETH from Across waits at its address.
        address thirteen = factory.accountOf(13);
        assertEq(thirteen.code.length, 0);
        deal(WETH, thirteen, 0.02 ether);
        vm.deal(thirteen, 0.002 ether);
        bytes memory registration = abi.encode(atlasAddress, _sign(factory, registrarKey, 13, atlasAddress));
        vm.txGasPrice(0.02 gwei);
        uint256 operatorBefore = operator.balance;
        vm.prank(operator);
        factory.deposit(13, 0.015 ether, 1, 0.001 ether, registration);
        assertGt(thirteen.code.length, 0, "created");
        assertEq(factory.atlasAddressOf(13), atlasAddress, "registered");
        uint256 withCreation = operator.balance - operatorBefore;
        // A wrong registration for an address already set is ignored: the deposit goes to the set address.
        bytes memory other = abi.encode(vm.addr(0xB0B5EC0), _sign(factory, registrarKey, 13, vm.addr(0xB0B5EC0)));
        deal(WETH, thirteen, 0.01 ether);
        operatorBefore = operator.balance;
        vm.prank(operator);
        factory.deposit(13, 0.008 ether, 1, 0.001 ether, other);
        assertEq(factory.atlasAddressOf(13), atlasAddress);
        // The first deposit paid back the creation and the registration too: about 100,000 units more.
        assertGt(
            withCreation, operator.balance - operatorBefore + 60_000 * 0.02 gwei, "the creation and the registration"
        );
        // A deposit with no registration, for an address not set, is refused.
        address fourteen = factory.accountOf(14);
        vm.deal(fourteen, 0.01 ether);
        vm.prank(operator);
        vm.expectRevert(SpinAtlasAccount.NoAtlasAddress.selector);
        factory.deposit(14, 0.005 ether, 1, 0.001 ether, "");
    }

    function test_theParentChainsFeeIsPaidBackOnceATransaction_andTheCapsHold() public {
        if (!on) return;
        _register();
        vm.deal(address(account), 0.05 ether);
        vm.txGasPrice(0.02 gwei);
        // A parent-chain fee of 0.00005 ETH for the transaction.
        vm.mockCall(
            0x000000000000000000000000000000000000006C,
            abi.encodeWithSignature("getCurrentTxL1GasFees()"),
            abi.encode(uint256(0.00005 ether))
        );
        // Two deposits in one transaction (an operator's contract, or an EIP-7702 wallet): the fee is paid back once.
        DepositTwice twice = new DepositTwice();
        factory.setOperator(address(twice), true);
        (uint256 first, uint256 second) = twice.run(factory);
        assertGt(first, second + 0.00004 ether, "the parent fee in the first call only");
        // In the next transaction, it is paid back again.
        uint256 a = operator.balance;
        vm.prank(operator);
        factory.deposit(12, 0.01 ether, 1, 0.001 ether, "");
        assertGt(operator.balance - a, 0.00005 ether);
        // A gas price above the cap is paid back at the cap; a refund above the largest is cut to it.
        factory.setGasCaps(0.01 gwei, 0.00001 ether, 60_000);
        vm.txGasPrice(5 gwei);
        a = operator.balance;
        vm.prank(operator);
        factory.deposit(12, 0.01 ether, 1, 0.001 ether, "");
        assertEq(operator.balance - a, 0.00001 ether);
    }

    function test_idle_dustDoesNotStopTheEthFromGoingHome() public {
        if (!on) return;
        // One unit of USDT0 cannot be swapped (it is worth less than the price's floor rounds to).
        deal(address(USDT0), address(account), 1);
        vm.deal(address(account), 0.01 ether);
        vm.warp(block.timestamp + 7 days);
        _mockPrice(10_000, 60);
        vm.prank(makeAddr("anyone"));
        account.sendHomeWhenIdle();
        assertEq(address(account).balance, 0, "the ETH went home");
        assertEq(USDT0.balanceOf(address(account)), 1, "the dust stays");
        // No price at all: the same.
        vm.deal(address(account), 0.01 ether);
        deal(address(USDT0), address(account), 100e6);
        _mockPrice(10_000, 2 days);
        account.sendHomeWhenIdle();
        assertEq(address(account).balance, 0);
        assertEq(USDT0.balanceOf(address(account)), 100e6);
        // The self-call is the account's alone.
        vm.expectRevert(SpinAtlasAccount.NotSelf.selector);
        account.swapHomeSelf(100e6);
    }

    function _contains(bytes memory hay, bytes memory needle) internal pure returns (bool) {
        if (needle.length > hay.length) return false;
        for (uint256 i; i + needle.length <= hay.length; i++) {
            bool same = true;
            for (uint256 j; j < needle.length; j++) {
                if (hay[i + j] != needle[j]) {
                    same = false;
                    break;
                }
            }
            if (same) return true;
        }
        return false;
    }
}

/**
 * The guard's ATLAS adapter on a Robinhood Chain fork, through the deployed guard with Spinner 12's
 * token-bound account: its ETH goes into Across's real SpokePool for its account on Arbitrum, and
 * the WETH Across pays it on the way home becomes its ETH.
 *
 *   RPC_URL=https://rpc.mainnet.chain.robinhood.com forge test --match-contract AtlasRobinhoodFork -vv
 */
contract AtlasRobinhoodForkTest is Test {
    SpinBotGuard constant GUARD = SpinBotGuard(payable(0xC82694a63cCf7b65d911d2Ad132159f8506d439b));
    address constant SPOKE = 0xD29C85F15DF544bA632C9E25829fd29d767d7978;
    address constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address constant ARB_WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address constant ACCOUNT = 0x0B97bE2c45d0358a1e94205AA1171CE4A748ab1B;

    AtlasAdapter adapter;
    SpinAtlasFactory factory;
    address operator = makeAddr("spin operator for the atlas fork test");
    bool on;

    function setUp() public {
        // The factory, as it is on Arbitrum: its address and its implementation's fix every account's.
        SpinAtlasAccount implementation = new SpinAtlasAccount(
            ARB_WETH,
            IERC20(address(1)),
            IOFT(address(2)),
            ISwapRouter02(address(3)),
            IAtlasSpokePool(address(4)),
            IPriceFeed(address(8)),
            4663,
            WETH,
            IERC6551RegistryAtlas(address(5)),
            address(6),
            address(7)
        );
        factory = new SpinAtlasFactory(address(implementation), 33002, bytes32(0), 33003, "", 500);
        string memory rpc = vm.envOr("RPC_URL", string(""));
        if (bytes(rpc).length > 0) {
            vm.createSelectFork(rpc);
            on = true;
        }
        adapter = new AtlasAdapter(SPOKE, WETH, 42161, ARB_WETH, address(factory), address(implementation), GUARD.collection());
        if (!on) return;
        address admin = GUARD.admin();
        vm.startPrank(admin);
        GUARD.addVenue(address(adapter));
        GUARD.setOperator(operator, true);
        vm.stopPrank();
        vm.prank(IOwnedAccount(ACCOUNT).owner());
        GUARD.configure(ACCOUNT, SpinBotGuard.Limits(0.05 ether, 1 ether, uint64(block.timestamp + 1 days)));
        vm.deal(ACCOUNT, 1 ether);
    }

    function _out(uint256 amount, uint256 output) internal view returns (bytes memory) {
        uint32 t = uint32(block.timestamp);
        return abi.encode(AtlasAdapter.Params(false, amount, output, address(0), t, t + 3600, 0));
    }

    /// Home with `amount` of the account's WETH: what a transfer delivered.
    function _home(uint256 amount) internal pure returns (bytes memory) {
        return abi.encode(AtlasAdapter.Params(true, amount, 0, address(0), 0, 0, 0));
    }

    function test_theAccountAddressIsTheFactorys() public view {
        for (uint256 id = 1; id < 40; id++) {
            assertEq(adapter.atlasAccountOf(id), factory.accountOf(id));
        }
    }

    function test_out_throughTheGuard_theEthGoesToTheSpinnersAccountOnArbitrum() public {
        if (!on) return;
        uint256 treasuryBefore = GUARD.treasury().balance;
        vm.recordLogs();
        vm.prank(operator);
        int256 delta = GUARD.trade(ACCOUNT, adapter, _out(0.01 ether, 0.00995 ether));
        assertEq(delta, -0.01 ether, "the ETH left the account");
        // The guard took its fee on the ETH that left, as on a buy.
        assertEq(GUARD.treasury().balance - treasuryBefore, (0.01 ether * uint256(GUARD.feeBps())) / 10_000);
        // Across's deposit names the Spinner's account on Arbitrum.
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 want = bytes32(uint256(uint160(factory.accountOf(12))));
        bool named;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != SPOKE) continue;
            for (uint256 k; k < logs[i].topics.length; k++) {
                if (logs[i].topics[k] == want) named = true;
            }
            bytes memory d = logs[i].data;
            for (uint256 j; j + 32 <= d.length; j += 32) {
                bytes32 w;
                assembly {
                    w := mload(add(add(d, 32), j))
                }
                if (w == want) named = true;
            }
        }
        assertTrue(named, "the deposit names Spinner 12's account on Arbitrum");
    }

    function test_out_theOwnersLimitsCount_andTheBoundsHold() public {
        if (!on) return;
        vm.startPrank(operator);
        // Above the owner's limit for one trade.
        vm.expectRevert(SpinBotGuard.OverTradeLimit.selector);
        GUARD.trade(ACCOUNT, adapter, _out(0.06 ether, 0.0598 ether));
        vm.expectRevert(AtlasAdapter.UnderMinimum.selector);
        GUARD.trade(ACCOUNT, adapter, _out(0.001 ether, 0.001 ether));
        vm.expectRevert(AtlasAdapter.RelayFeeTooHigh.selector);
        GUARD.trade(ACCOUNT, adapter, _out(0.01 ether, 0.009 ether));
        vm.expectRevert(AtlasAdapter.OutputOverInput.selector);
        GUARD.trade(ACCOUNT, adapter, _out(0.01 ether, 0.011 ether));
        // The bound on the relay fee: 0.3% and 0.00003 ETH. And Across has at least 10 minutes to fill.
        vm.expectRevert(AtlasAdapter.RelayFeeTooHigh.selector);
        GUARD.trade(ACCOUNT, adapter, _out(0.01 ether, 0.00993 ether));
        uint32 t = uint32(block.timestamp);
        bytes memory soon = abi.encode(AtlasAdapter.Params(false, 0.01 ether, 0.00995 ether, address(0), t, t + 60, 0));
        vm.expectRevert(AtlasAdapter.FillTooSoon.selector);
        GUARD.trade(ACCOUNT, adapter, soon);
        vm.stopPrank();
    }

    function test_home_throughTheGuard_theWethAcrossPaidBecomesTheAccountsEth() public {
        if (!on) return;
        vm.prank(operator);
        vm.expectRevert(AtlasAdapter.NothingToUnwrap.selector);
        GUARD.trade(ACCOUNT, adapter, _home(1 ether));
        vm.deal(address(this), 3 ether);
        // A gift of a little WETH is not a trade: each trade refunds the operator's gas from the account.
        IWrapped(WETH).deposit{value: 0.001 ether}();
        IWrapped(WETH).transfer(ACCOUNT, 0.001 ether);
        vm.prank(operator);
        vm.expectRevert(AtlasAdapter.NothingToUnwrap.selector);
        GUARD.trade(ACCOUNT, adapter, _home(1 ether));
        // Across pays a contract in WETH: 0.02 arrives.
        IWrapped(WETH).deposit{value: 0.02 ether}();
        IWrapped(WETH).transfer(ACCOUNT, 0.02 ether);
        (AtlasAdapter.Call[] memory calls, AtlasAdapter.Route memory route) = adapter.plan(ACCOUNT, _home(0.021 ether));
        assertEq(calls.length, 1);
        assertEq(calls[0].target, WETH);
        assertEq(calls[0].value, 0);
        assertEq(route.token, WETH);
        assertTrue(route.open);
        uint256 treasuryBefore = GUARD.treasury().balance;
        vm.prank(operator);
        int256 delta = GUARD.trade(ACCOUNT, adapter, _home(0.021 ether));
        assertEq(delta, 0.021 ether, "all the WETH became ETH");
        assertEq(IWrapped(WETH).balanceOf(ACCOUNT), 0);
        // The guard took its fee on the ETH that came in, as on a sale.
        assertEq(GUARD.treasury().balance - treasuryBefore, (0.021 ether * uint256(GUARD.feeBps())) / 10_000);
        // It runs with the owner's limits at zero too, as a sale does: money on its way home is never stuck.
        IWrapped(WETH).deposit{value: 0.01 ether}();
        IWrapped(WETH).transfer(ACCOUNT, 0.01 ether);
        vm.prank(IOwnedAccount(ACCOUNT).owner());
        GUARD.configure(ACCOUNT, SpinBotGuard.Limits(0, 0, uint64(block.timestamp + 1 days)));
        vm.prank(operator);
        assertEq(GUARD.trade(ACCOUNT, adapter, _home(0.01 ether)), 0.01 ether);
    }

    function test_home_unwrapsWhatTheTransferDelivered_theHoldersOwnWethStaysWeth() public {
        if (!on) return;
        // The holder keeps 1 WETH in the account; a transfer home then delivers 0.02.
        vm.deal(address(this), 3 ether);
        IWrapped(WETH).deposit{value: 1.02 ether}();
        IWrapped(WETH).transfer(ACCOUNT, 1.02 ether);
        uint256 treasuryBefore = GUARD.treasury().balance;
        vm.prank(operator);
        int256 delta = GUARD.trade(ACCOUNT, adapter, _home(0.02 ether));
        assertEq(delta, 0.02 ether, "the delivered amount became ETH");
        assertEq(IWrapped(WETH).balanceOf(ACCOUNT), 1 ether, "the holder's WETH is as it was");
        assertEq(GUARD.treasury().balance - treasuryBefore, (0.02 ether * uint256(GUARD.feeBps())) / 10_000, "the fee is on the delivered amount only");
        // No amount, or one under the least: no trade.
        vm.prank(operator);
        vm.expectRevert(AtlasAdapter.NothingToUnwrap.selector);
        GUARD.trade(ACCOUNT, adapter, _home(0));
        vm.prank(operator);
        vm.expectRevert(AtlasAdapter.NothingToUnwrap.selector);
        GUARD.trade(ACCOUNT, adapter, _home(0.001 ether));
    }

    function test_onlyAccountsOfTheAdaptersCollectionTradeThroughIt() public {
        if (!on) return;
        assertEq(adapter.collection(), GUARD.collection());
        // The account of the same token id in another collection: its money would reach the first collection's account.
        address other = IOtherCollectionAccounts(0x000000006551c19487814612e58FE06813775758).createAccount(
            0x41C8f39463A868d3A88af00cd0fe7102F30E44eC, bytes32(0), block.chainid, makeAddr("another collection"), 12
        );
        vm.expectRevert(AtlasAdapter.NotThisCollection.selector);
        adapter.plan(other, _out(0.01 ether, 0.00995 ether));
        vm.expectRevert(AtlasAdapter.NotThisCollection.selector);
        adapter.plan(other, _home(0.02 ether));
    }
}

interface IOtherCollectionAccounts {
    function createAccount(address implementation, bytes32 salt, uint256 chainId, address tokenContract, uint256 tokenId)
        external
        returns (address);
}

/// The message the registrar signs for a Spinner's ATLAS address (apps/signer), the same here and there.
contract AtlasAddressMessageTest is Test {
    function test_theSignersVector() public {
        vm.chainId(42161);
        SpinAtlasFactory factory = new SpinAtlasFactory(address(1), 33002, bytes32(0), 33003, "", 500);
        address f = 0x1111111111111111111111111111111111111111;
        vm.etch(f, address(factory).code);
        assertEq(
            SpinAtlasFactory(f).atlasAddressMessage(12, 0x2222222222222222222222222222222222222222),
            0xcf3eef47c6090de9006bd539e9be1c999bf1362ebcb28b72551275e8775225af
        );
    }

    /// The account of an agent, as the signer and the worker work it out off chain.
    function test_theAccountVector() public {
        SpinAtlasFactory factory = new SpinAtlasFactory(
            0x3333333333333333333333333333333333333333, 33002, bytes32(0), 33003, "", 500
        );
        address f = 0x1111111111111111111111111111111111111111;
        vm.etch(f, address(factory).code);
        assertEq(SpinAtlasFactory(f).accountOf(12), 0x7d2f7Cf7fF25F483a9aB1B78C4CA7Ea74c50cCE0);
    }
}
