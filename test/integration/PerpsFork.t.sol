// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IVenueAdapter} from "../../src/bots/IVenueAdapter.sol";
import {HyperliquidAdapter} from "../../src/bots/adapters/HyperliquidAdapter.sol";
import {SpinPerpsAccount, ICoreDepositWallet, ISpokePool} from "../../src/perps/SpinPerpsAccount.sol";
import {SpinPerpsFactory} from "../../src/perps/SpinPerpsFactory.sol";
import {SpinPerpsInbox, IERC6551RegistryAccount} from "../../src/perps/SpinPerpsInbox.sol";

interface IExecute {
    function execute(address to, uint256 value, bytes calldata data, uint8 operation) external payable returns (bytes memory);
}

/**
 * The perps account on a fork of HyperEVM, against Circle's USDC and CoreDepositWallet, HyperCore's
 * CoreWriter and Across's SpokePool as deployed.
 *
 *   HYPEREVM_RPC_URL=https://rpc.hyperliquid.xyz/evm forge test --match-contract PerpsHyperEvmFork -vv
 */
contract PerpsHyperEvmFork is Test {
    IERC20 constant USDC = IERC20(0xb88339CB7199b77E23DB6E890353E22632Ba630f);
    address constant CORE_DEPOSIT_WALLET = 0x6B9E773128f453f5c2C60935Ee2DE2CBc5390A24;
    address constant SPOKE_POOL = 0x35E63eA3eb0fb7A3bc543C71FB66412e1F6B0E04;
    address constant USDG_HOME = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    uint256 constant HOME_CHAIN = 4663;

    SpinPerpsFactory factory;
    SpinPerpsAccount perps;
    address inbox = makeAddr("inbox");
    address operator = makeAddr("operator");
    bool forked;

    function setUp() public {
        string memory rpc = vm.envOr("HYPEREVM_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return; // every test below skips
        vm.createSelectFork(rpc);
        forked = true;
        factory = new SpinPerpsFactory(address(_implementation()));
        factory.setOperator(operator, true);
        factory.setBuilder(0x01cDf3f5E76E72EAC2b634535c281Ae680696B26, 100);
        perps = SpinPerpsAccount(factory.create(11));
        deal(address(USDC), address(perps), 500e6);
    }

    function _implementation() internal returns (SpinPerpsAccount) {
        return new SpinPerpsAccount(
            USDC, ICoreDepositWallet(CORE_DEPOSIT_WALLET), ISpokePool(SPOKE_POOL), HOME_CHAIN, USDG_HOME, inbox
        );
    }

    function test_fork_deploys_within_a_small_block() public {
        if (!forked) return;
        // Each deployment is its own transaction, and each must fit a 3,000,000 gas block.
        uint256 gasBefore = gasleft();
        address implementation = address(_implementation());
        uint256 used = gasBefore - gasleft();
        emit log_named_uint("the account implementation, gas", used);
        assertLt(used, 2_500_000);
        gasBefore = gasleft();
        new SpinPerpsFactory(implementation);
        used = gasBefore - gasleft();
        emit log_named_uint("the factory, gas", used);
        assertLt(used, 2_500_000);
        gasBefore = gasleft();
        factory.create(12);
        emit log_named_uint("one account, gas", gasBefore - gasleft());
    }

    function test_fork_sendHome_is_a_deposit_across_takes() public {
        if (!forked) return;
        uint256 poolBefore = USDC.balanceOf(SPOKE_POOL);
        vm.recordLogs();
        vm.prank(operator);
        perps.sendHome(100e6, 99_930_000, address(0), uint32(block.timestamp), uint32(block.timestamp + 1 hours), 0);
        assertEq(USDC.balanceOf(address(perps)), 400e6);
        assertEq(USDC.balanceOf(SPOKE_POOL) - poolBefore, 100e6);
        assertEq(USDC.allowance(address(perps), SPOKE_POOL), 0);
        assertGt(vm.getRecordedLogs().length, 0);
    }

    function test_fork_the_idle_terms_are_a_deposit_across_takes() public {
        if (!forked) return;
        // Seven days with no ping: anyone sends it home, on the contract's own terms.
        skip(7 days);
        uint256 poolBefore = USDC.balanceOf(SPOKE_POOL);
        perps.sendHomeWhenIdle(100e6);
        assertEq(USDC.balanceOf(SPOKE_POOL) - poolBefore, 100e6);
    }

    function test_fork_toCore_goes_through_circles_deposit_contract() public {
        if (!forked) return;
        vm.prank(operator);
        perps.toCore(100e6, 0);
        assertEq(USDC.balanceOf(address(perps)), 400e6);
        assertEq(USDC.allowance(address(perps), CORE_DEPOSIT_WALLET), 0);
    }

    function test_fork_core_actions_are_accepted_by_the_core_writer() public {
        if (!forked) return;
        vm.startPrank(operator);
        perps.setUp(makeAddr("agent"));
        perps.fromCore(50e6, 50e6);
        perps.sendToSelf(0, type(uint32).max, 50e6);
        perps.setAbstraction(1);
        vm.stopPrank();
    }
}

/**
 * The adapter and the inbox on a fork of Robinhood Chain, against USDG, Across's SpokePool, the
 * ERC-6551 registry and a deployed Spinner account.
 *
 *   RPC_URL=<rpc> forge test --match-contract PerpsHomeFork -vv
 */
contract PerpsHomeFork is Test {
    IERC20 constant USDG = IERC20(0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168);
    address constant SPOKE_POOL = 0xD29C85F15DF544bA632C9E25829fd29d767d7978;
    IERC6551RegistryAccount constant REGISTRY = IERC6551RegistryAccount(0x000000006551c19487814612e58FE06813775758);
    address constant ACCOUNT_V3 = 0x41C8f39463A868d3A88af00cd0fe7102F30E44eC;
    address constant COLLECTION = 0xcdbCe79E9a7C6815E7E2926F410A92ab666FDFB5;
    /// Spinner 11's token-bound account.
    uint256 constant TOKEN_ID = 11;
    address constant ACCOUNT = 0x3b4977f07F5565BA4fDB6cBE20B67197c6De8205;
    address constant USDC_PERPS = 0xb88339CB7199b77E23DB6E890353E22632Ba630f;

    SpinPerpsInbox inbox;
    HyperliquidAdapter adapter;
    address perpsFactory = makeAddr("perpsFactory");
    address perpsImplementation = makeAddr("perpsImplementation");
    bool forked;

    function setUp() public {
        string memory rpc = vm.envOr("RPC_URL", string(""));
        if (bytes(rpc).length == 0) return; // every test below skips
        vm.createSelectFork(rpc);
        forked = true;
        inbox = new SpinPerpsInbox(SPOKE_POOL, USDG, REGISTRY, ACCOUNT_V3, COLLECTION);
        adapter = new HyperliquidAdapter(
            SPOKE_POOL, address(USDG), inbox, 999, USDC_PERPS, perpsFactory, perpsImplementation, bytes32(uint256(1)), COLLECTION
        );
    }

    function test_fork_inbox_knows_a_deployed_spinner_account() public {
        if (!forked) return;
        assertEq(inbox.accountOf(TOKEN_ID), ACCOUNT);
    }

    function test_fork_the_way_out_is_a_deposit_across_takes() public {
        if (!forked) return;
        deal(address(USDG), ACCOUNT, 200e6);
        bytes memory params = abi.encode(
            HyperliquidAdapter.Params(false, 200e6, 199_860_000, address(0), uint32(block.timestamp), uint32(block.timestamp + 1 hours), 0)
        );
        (IVenueAdapter.Call[] memory calls,) = adapter.plan(ACCOUNT, params);
        uint256 poolBefore = USDG.balanceOf(SPOKE_POOL);
        // The guard runs the calls from the account; here the account itself does.
        for (uint256 i = 0; i < calls.length; i++) {
            vm.prank(ACCOUNT);
            (bool ok,) = calls[i].target.call{value: calls[i].value}(calls[i].data);
            assertTrue(ok, "call went through");
        }
        assertEq(USDG.balanceOf(ACCOUNT), 0);
        assertEq(USDG.balanceOf(SPOKE_POOL) - poolBefore, 200e6);
        assertEq(USDG.allowance(ACCOUNT, SPOKE_POOL), 0);
    }

    function test_fork_the_way_home_pays_the_spinners_account() public {
        if (!forked) return;
        // Across sends the token, then calls the inbox with the message.
        deal(address(USDG), address(inbox), 150e6);
        vm.prank(SPOKE_POOL);
        inbox.handleV3AcrossMessage(address(USDG), 150e6, address(0), abi.encode(TOKEN_ID));
        uint256 before = USDG.balanceOf(ACCOUNT);
        vm.prank(ACCOUNT);
        assertEq(inbox.claim(), 150e6);
        assertEq(USDG.balanceOf(ACCOUNT) - before, 150e6);
    }
}
