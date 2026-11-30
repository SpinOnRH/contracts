// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    SpinAtlasAccount,
    ISwapRouter02,
    IOFT,
    IAtlasSpokePool,
    IERC6551RegistryAtlas
} from "../../src/atlas/SpinAtlasAccount.sol";
import {SpinAtlasFactory} from "../../src/atlas/SpinAtlasFactory.sol";
import {AtlasAdapter} from "../../src/bots/adapters/AtlasAdapter.sol";

/**
 * The ATLAS accounts on an Arbitrum fork, against the real Uniswap router, USDT0's OFT and Across's
 * SpokePool. The way in sends exactly the transfer LayerZero's Value Transfer API built for the
 * builder wallet's deposit of 30 November (its options and compose message, decoded), to the
 * recipient the factory holds. Skipped without an RPC:
 *
 *   ARBITRUM_RPC_URL=https://arb1.arbitrum.io/rpc forge test --match-contract AtlasArbitrumFork -vv
 */
contract AtlasArbitrumForkTest is Test {
    address constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    IERC20 constant USDT0 = IERC20(0xFd086bC7CD5C481DCC9C85ebE478A1C0b69FCbb9);
    IOFT constant OFT = IOFT(0x14E4A1B13bf7F943c8ff7C51fb60FA964A298D92);
    ISwapRouter02 constant ROUTER = ISwapRouter02(0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45);
    IAtlasSpokePool constant SPOKE = IAtlasSpokePool(0xe35e9842fceaCA96570B734083f4a58e8F7C5f2A);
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
    address constant BUILDER = 0x32B92333399Fb7289D3A7d93685a60CC182B2baa;

    SpinAtlasFactory factory;
    SpinAtlasAccount account;
    address operator = makeAddr("operator");
    address payable treasury = payable(makeAddr("spin treasury for the atlas fork test"));
    uint256 atlasKey = 0xA71A5;
    address atlasAddress = vm.addr(0xA71A5);
    bool on;

    function setUp() public {
        string memory rpc = vm.envOr("ARBITRUM_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return; // every test below skips
        vm.createSelectFork(rpc);
        on = true;
        SpinAtlasAccount implementation = new SpinAtlasAccount(
            WETH, USDT0, OFT, ROUTER, SPOKE, HOME_CHAIN, HOME_WETH, REGISTRY, ACCOUNT_V3, SPINNERS
        );
        factory = new SpinAtlasFactory(address(implementation), ATLAS_EID, COMPOSER, ATLAS_CHAIN, OPTIONS, 500, 50);
        factory.setOperator(operator, true);
        // An address with no code on the fork: its balance is what it was sent.
        assertEq(treasury.code.length, 0);
        factory.setTreasury(treasury);
        account = SpinAtlasAccount(payable(factory.create(12)));
    }

    function test_theTransferIsTheApisOwn_toTheAddressTheFactoryHolds() public {
        if (!on) return;
        vm.expectRevert(SpinAtlasAccount.NoAtlasAddress.selector);
        account.atlasSendParam(1e6);
        // The builder's own deposit, rebuilt for its recipient: the same fields, byte for byte (a test
        // key stands in for the builder's, whose key is not here: the recipient part is its address).
        _register(12, atlasKey);
        IOFT.SendParam memory p = account.atlasSendParam(1e6);
        assertEq(p.dstEid, ATLAS_EID);
        assertEq(p.to, COMPOSER);
        assertEq(p.amountLD, 1e6);
        assertEq(p.extraOptions, OPTIONS);
        assertEq(
            p.composeMsg,
            bytes.concat(
                hex"00000000000000000000000000000000000000000000000000000000000080eb00000000000000000000000000000000000000000000000000000000000000400000000000000000000000000000000000000000000000000000000000000014",
                abi.encodePacked(atlasAddress, bytes12(0))
            )
        );
        assertEq(p.oftCmd, "");
        // Set once: not changed again, even with a valid signature.
        uint256 other = 0x5B1A7A5B0B12;
        bytes memory sig = _sign(other, 12, vm.addr(other));
        vm.expectRevert(SpinAtlasFactory.AtlasAddressIsSet.selector);
        factory.setAtlasAddress(12, vm.addr(other), sig);
        // Without the address's own signature (an operator alone, another key, another token id), not set.
        bytes memory wrongKey = _sign(atlasKey, 13, vm.addr(other));
        bytes memory wrongId = _sign(other, 14, vm.addr(other));
        vm.prank(operator);
        vm.expectRevert(SpinAtlasFactory.BadSignature.selector);
        factory.setAtlasAddress(13, vm.addr(other), wrongKey);
        vm.expectRevert(SpinAtlasFactory.BadSignature.selector);
        factory.setAtlasAddress(13, vm.addr(other), wrongId);
    }

    function test_deposit_swapsEthAndSendsAllTheUsdt0ToAtlas() public {
        if (!on) return;
        _register(12, atlasKey);
        vm.deal(address(account), 0.05 ether);
        uint256 supply = USDT0.totalSupply();
        vm.recordLogs();
        vm.prank(operator);
        (uint256 sent, uint256 lzFee) = account.deposit(0.04 ether, 1);
        // About 0.04 ETH of USDT0 left Arbitrum (burned by its OFT), none stays, and the fee came from the rest.
        assertGt(sent, 10e6, "some USDT0 was sent");
        assertEq(USDT0.balanceOf(address(account)), 0);
        assertEq(supply - USDT0.totalSupply(), sent, "USDT0 left Arbitrum");
        assertGt(lzFee, 0);
        assertEq(address(account).balance, 0.01 ether - lzFee);
        assertEq(USDT0.allowance(address(account), address(OFT)), 0);
        // The LayerZero packet names the composer and carries the recipient.
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool seen;
        for (uint256 i; i < logs.length; i++) {
            bytes memory data = logs[i].data;
            if (_contains(data, abi.encodePacked(atlasAddress))) seen = true;
        }
        assertTrue(seen, "the recipient is in the message");
        // Only an operator.
        vm.expectRevert(SpinAtlasAccount.NotOperator.selector);
        account.deposit(0.001 ether, 1);
    }

    function test_sendHome_swapsToEthAndSendsItToTheSpinnersOwnAccount() public {
        if (!on) return;
        assertEq(account.homeAccount(), SPINNER_12_ACCOUNT, "the registry's address of Spinner 12's account");
        deal(address(USDT0), address(account), 100e6);
        vm.prank(operator);
        vm.recordLogs();
        // 100 USDT0 to ETH, then 0.02 ETH home: 0.5% to the treasury, the rest through Across.
        account.sendHome(
            100e6, 1, 0.02 ether, 0.0198 ether, address(0), uint32(block.timestamp), uint32(block.timestamp + 3600), 0
        );
        assertEq(treasury.balance, 0.0001 ether);
        assertEq(USDT0.balanceOf(address(account)), 0);
        assertGt(address(account).balance, 0, "the swap's other ETH stays for the next transfer");
        // Across's deposit: to Spinner 12's account on its home chain, native ETH in and out.
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool seen;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(SPOKE)) continue;
            if (_contains(logs[i].data, abi.encode(SPINNER_12_ACCOUNT))) seen = true;
            for (uint256 t; t < logs[i].topics.length; t++) {
                if (logs[i].topics[t] == bytes32(uint256(uint160(SPINNER_12_ACCOUNT)))) seen = true;
            }
        }
        assertTrue(seen, "Across's deposit names Spinner 12's account");
        // An output above the input, or a relay fee above the bound, is refused.
        vm.startPrank(operator);
        vm.expectRevert(SpinAtlasAccount.OutputOverInput.selector);
        account.sendHome(
            0, 0, 0.004 ether, 0.004 ether, address(0), uint32(block.timestamp), uint32(block.timestamp + 3600), 0
        );
        vm.expectRevert(SpinAtlasAccount.RelayFeeTooHigh.selector);
        account.sendHome(
            0, 0, 0.004 ether, 0.003 ether, address(0), uint32(block.timestamp), uint32(block.timestamp + 3600), 0
        );
        vm.stopPrank();
    }

    function test_idle_anyoneSendsEverythingHome_andTheAdminCannotTakeIt() public {
        if (!on) return;
        deal(address(USDT0), address(account), 50e6);
        vm.deal(address(account), 0.001 ether);
        // An unfilled Across transfer refunded as WETH goes home too.
        deal(WETH, address(account), 0.002 ether);
        vm.expectRevert(SpinAtlasAccount.NotIdle.selector);
        account.sendHomeWhenIdle(1);
        // The admin cannot withdraw the Spinner's ETH or USDT0.
        vm.expectRevert(SpinAtlasAccount.Stays.selector);
        account.withdrawEth(1);
        vm.expectRevert(SpinAtlasAccount.Stays.selector);
        account.withdrawToken(address(USDT0), 1);
        vm.warp(block.timestamp + 7 days);
        vm.prank(makeAddr("anyone"));
        account.sendHomeWhenIdle(1);
        assertEq(USDT0.balanceOf(address(account)), 0);
        assertEq(IERC20(WETH).balanceOf(address(account)), 0);
        assertEq(address(account).balance, 0);
        assertGt(treasury.balance, 0);
    }

    function _sign(uint256 key, uint256 tokenId, address atlas) internal view returns (bytes memory) {
        bytes32 digest = keccak256(
            abi.encodePacked("\x19Ethereum Signed Message:\n32", factory.atlasAddressMessage(tokenId, atlas))
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    function _register(uint256 tokenId, uint256 key) internal {
        factory.setAtlasAddress(tokenId, vm.addr(key), _sign(key, tokenId, vm.addr(key)));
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
 * The guard's ATLAS adapter on a Robinhood Chain fork: Spinner 12's token-bound account sends ETH
 * through Across's real SpokePool to its account on Arbitrum, whose address is the factory's there.
 *
 *   RPC_URL=https://rpc.mainnet.chain.robinhood.com forge test --match-contract AtlasRobinhoodFork -vv
 */
contract AtlasRobinhoodForkTest is Test {
    address constant SPOKE = 0xD29C85F15DF544bA632C9E25829fd29d767d7978;
    address constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address constant ARB_WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address constant SPINNER_12_ACCOUNT = 0x0B97bE2c45d0358a1e94205AA1171CE4A748ab1B;

    AtlasAdapter adapter;
    SpinAtlasFactory factory;
    bool on;

    function setUp() public {
        // The factory, as it is on Arbitrum: its address and its implementation's fix every account's.
        SpinAtlasAccount implementation = new SpinAtlasAccount(
            ARB_WETH,
            IERC20(address(1)),
            IOFT(address(2)),
            ISwapRouter02(address(3)),
            IAtlasSpokePool(address(4)),
            4663,
            WETH,
            IERC6551RegistryAtlas(address(5)),
            address(6),
            address(7)
        );
        factory = new SpinAtlasFactory(address(implementation), 33002, bytes32(0), 33003, "", 500, 50);
        string memory rpc = vm.envOr("RPC_URL", string(""));
        if (bytes(rpc).length > 0) {
            vm.createSelectFork(rpc);
            on = true;
        }
        adapter = new AtlasAdapter(SPOKE, WETH, 42161, ARB_WETH, address(factory), address(implementation));
    }

    function test_theAccountAddressIsTheFactorys() public view {
        for (uint256 id = 1; id < 40; id++) {
            assertEq(adapter.atlasAccountOf(id), factory.accountOf(id));
        }
    }

    function test_plan_sendsTheSpinnersEthToItsOwnAccountOnArbitrum() public {
        if (!on) return;
        uint32 now_ = uint32(block.timestamp);
        bytes memory params =
            abi.encode(AtlasAdapter.Params(0.01 ether, 0.0099 ether, address(0), now_, now_ + 3600, 0));
        (AtlasAdapter.Call[] memory calls, AtlasAdapter.Route memory route) = adapter.plan(SPINNER_12_ACCOUNT, params);
        assertEq(calls.length, 1);
        assertEq(calls[0].target, SPOKE);
        assertEq(calls[0].value, 0.01 ether);
        assertEq(route.token, address(0), "no token: the guard counts the ETH");
        // Run the call as the account would: native ETH into Across, to the account on Arbitrum.
        vm.deal(SPINNER_12_ACCOUNT, 1 ether);
        uint256 before = SPINNER_12_ACCOUNT.balance;
        vm.recordLogs();
        vm.prank(SPINNER_12_ACCOUNT);
        (bool ok,) = calls[0].target.call{value: calls[0].value}(calls[0].data);
        assertTrue(ok, "Across took the deposit");
        assertEq(before - SPINNER_12_ACCOUNT.balance, 0.01 ether);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool named;
        address recipient = factory.accountOf(12);
        for (uint256 i; i < logs.length; i++) {
            for (uint256 t; t < logs[i].topics.length; t++) {
                if (logs[i].topics[t] == bytes32(uint256(uint160(recipient)))) named = true;
            }
            if (!named && logs[i].emitter == SPOKE) {
                bytes memory d = logs[i].data;
                bytes32 want = bytes32(uint256(uint160(recipient)));
                for (uint256 j; j + 32 <= d.length; j += 32) {
                    bytes32 w;
                    assembly {
                        w := mload(add(add(d, 32), j))
                    }
                    if (w == want) named = true;
                }
            }
        }
        assertTrue(named, "the deposit names Spinner 12's account on Arbitrum");
    }

    function test_plan_refusesAnAmountUnderTheMinimum_orAHighRelayFee() public {
        if (!on) return;
        uint32 now_ = uint32(block.timestamp);
        vm.expectRevert(AtlasAdapter.UnderMinimum.selector);
        adapter.plan(
            SPINNER_12_ACCOUNT, abi.encode(AtlasAdapter.Params(0.001 ether, 0.001 ether, address(0), now_, now_, 0))
        );
        vm.expectRevert(AtlasAdapter.RelayFeeTooHigh.selector);
        adapter.plan(
            SPINNER_12_ACCOUNT, abi.encode(AtlasAdapter.Params(0.01 ether, 0.009 ether, address(0), now_, now_, 0))
        );
        vm.expectRevert(AtlasAdapter.OutputOverInput.selector);
        adapter.plan(
            SPINNER_12_ACCOUNT, abi.encode(AtlasAdapter.Params(0.01 ether, 0.011 ether, address(0), now_, now_, 0))
        );
    }
}

/// The message the signer signs for a Spinner's ATLAS address (apps/signer), the same here and there.
contract AtlasAddressMessageTest is Test {
    function test_theSignersVector() public {
        vm.chainId(42161);
        SpinAtlasFactory factory = new SpinAtlasFactory(address(1), 33002, bytes32(0), 33003, "", 500, 50);
        address f = 0x1111111111111111111111111111111111111111;
        vm.etch(f, address(factory).code);
        assertEq(
            SpinAtlasFactory(f).atlasAddressMessage(12, 0x2222222222222222222222222222222222222222),
            0xcf3eef47c6090de9006bd539e9be1c999bf1362ebcb28b72551275e8775225af
        );
    }
}
