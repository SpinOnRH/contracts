// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {SpinBotGuard, IERC6551Registry} from "../../src/bots/SpinBotGuard.sol";
import {FoboAdapter} from "../../src/bots/adapters/FoboAdapter.sol";
import {HookList} from "../../src/bots/HookList.sol";
import {IVenueAdapter} from "../../src/bots/IVenueAdapter.sol";
import {IERC20} from "../../src/interfaces/IERC20.sol";
import {Spinners} from "../../src/collection/Spinners.sol";

interface ITokenboundAgents {
    function setPermissions(address[] calldata callers, bool[] calldata permissions) external;
    function execute(address to, uint256 value, bytes calldata data, uint8 operation) external payable returns (bytes memory);
}

interface IRegistryCreateAgents {
    function createAccount(address implementation, bytes32 salt, uint256 chainId, address tokenContract, uint256 tokenId)
        external
        returns (address);
}

interface IIdentityAgents {
    struct MetadataEntry {
        string metadataKey;
        bytes metadataValue;
    }

    function register(string memory agentURI, MetadataEntry[] memory metadata) external returns (uint256 agentId);
    function balanceOf(address owner) external view returns (uint256);
}

interface IAgentToken {
    function canReceive(address to) external view returns (bool);
}

interface IAgentFactory {
    struct LaunchParams {
        string name;
        string ticker;
        string metadataURI;
        bytes32 salt;
        address quote;
        uint256 devBuyTokens;
        uint256 devBuyMaxCost;
        int24 tickStart;
        uint256 deadline;
        bytes signature;
        uint8 vestMonths;
    }

    function launch(LaunchParams calldata lp) external payable returns (address token, bytes32 poolId);
    function launchStartDigest(address creator, bytes32 salt, address quote, string calldata name, string calldata ticker, int24 tickStart, uint256 deadline)
        external
        view
        returns (bytes32);
    function startTickRange(address quote) external view returns (int24 low, int24 high);
    function predictToken(address creator, bytes32 salt, string calldata name, string calldata ticker) external view returns (address);
    function setStartSigner(address signer) external;
    function owner() external view returns (address);
}

interface IAgentHookPools {
    function pools(bytes32 poolId)
        external
        view
        returns (address token, address creator, uint40 launchedAt, int24 tickStart, int24 tickF, int24 refTick, uint64 refBlock, uint64 lastRaiseBlock, uint128 snipePot, uint128 snipeReleased, uint8 merged, uint128 liqBand, uint256 pot, uint256 creatorOwed, uint256 reserve);
}

/**
 * A draft for the plan (FOBO agents-only tokens, 2026-11-26): fobo's agents-only stack ("oak") on
 * a fork. An agents-only token can be received only by a wallet that holds an ERC-8004 identity
 * (the registry a Spinner's account registers in at activation). FoboAdapter, deployed a second
 * time for that stack's hook, trades it for such an account through the guard; the same account
 * launches one.
 *
 *   RPC_URL=<archive rpc> forge test --match-contract FoboAgentsFork -vv
 */
contract FoboAgentsFork is Test {
    IERC6551Registry constant REGISTRY = IERC6551Registry(0x000000006551c19487814612e58FE06813775758);
    address constant ACCOUNT_V3 = 0x41C8f39463A868d3A88af00cd0fe7102F30E44eC;
    uint256 constant PINNED_BLOCK = 123_574_000;

    address constant UNIVERSAL_ROUTER = 0x8876789976dEcBfCbBbe364623C63652db8C0904;
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    IIdentityAgents constant IDENTITY = IIdentityAgents(0x8004A169FB4a3325136EB29fA0ceB6D2e539a432);

    address constant FOBO_HOOK = 0x0Af57F62982D03066ef917AcAd87F771c06528Ec;
    address constant AGENT_HOOK = 0xc9AC1cd282Ee34249f28BAD57C656854009d68eC;
    IAgentFactory constant AGENT_FACTORY = IAgentFactory(0x15CabA42EE5CB1Bb9aE8aC5c109da9848B83e7c8);
    /// BEEP: agents-only, ETH-paired, launched 2026-11-25.
    address constant BEEP = 0xC544398D630A2DF25683CAAc931B2c2A88f79cb5;
    uint256 constant ONE_POOL_GAS = 1_600_000;

    SpinBotGuard guard;
    FoboAdapter open;
    FoboAdapter agents;
    address account;
    address admin = makeAddr("admin");
    address treasury = makeAddr("treasury");
    address operator = makeAddr("operator");
    address holder = makeAddr("holder");

    function setUp() public {
        string memory rpc = vm.envOr("RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc, PINNED_BLOCK);
        vm.etch(0x000000000000000000000000000000000000006C, "");

        Spinners spinners = new Spinners("Spinners", "SPIN", 7777, admin, payable(treasury), 500, "ipfs://art/", address(REGISTRY), ACCOUNT_V3);
        vm.prank(admin);
        spinners.setMintOpen(true);
        vm.startPrank(holder);
        spinners.mint(1);
        spinners.activate(1);
        vm.stopPrank();
        account = IRegistryCreateAgents(address(REGISTRY)).createAccount(ACCOUNT_V3, bytes32(0), block.chainid, address(spinners), 1);
        vm.deal(account, 1 ether);

        guard = new SpinBotGuard(REGISTRY, ACCOUNT_V3, address(spinners), admin, treasury, 50, 1 gwei, 0.001 ether, 110_000, 80_000);
        HookList list = new HookList(new address[](0));
        open = new FoboAdapter(UNIVERSAL_ROUTER, PERMIT2, WETH, FOBO_HOOK, list);
        agents = new FoboAdapter(UNIVERSAL_ROUTER, PERMIT2, WETH, AGENT_HOOK, list);
        vm.startPrank(admin);
        guard.setOperator(operator, true);
        guard.addVenue(address(open));
        guard.addVenue(address(agents));
        vm.stopPrank();

        vm.startPrank(holder);
        address[] memory callers = new address[](1);
        callers[0] = address(guard);
        bool[] memory perms = new bool[](1);
        perms[0] = true;
        ITokenboundAgents(account).setPermissions(callers, perms);
        guard.configure(account, SpinBotGuard.Limits(0.2 ether, 1 ether, uint64(block.timestamp + 30 days)));
        vm.stopPrank();
    }

    modifier forked() {
        if (address(guard) == address(0)) {
            emit log("skipped: set RPC_URL to run the fork tests");
            return;
        }
        _;
    }

    /// What the app asks the holder to sign at activation: the account registers its identity.
    function _register() internal {
        IIdentityAgents.MetadataEntry[] memory none = new IIdentityAgents.MetadataEntry[](0);
        vm.prank(holder);
        ITokenboundAgents(account).execute(address(IDENTITY), 0, abi.encodeCall(IIdentityAgents.register, ("https://spin.trading/agent/1", none)), 0);
    }

    function _params(bool buy, uint256 amountIn) internal pure returns (bytes memory) {
        FoboAdapter.Hop memory hop;
        return abi.encode(FoboAdapter.Params(buy, BEEP, address(0), amountIn, 1, hop));
    }

    function _trade(FoboAdapter venue, bytes memory params) internal returns (bool ok, bytes memory answer) {
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 1);
        vm.prank(operator);
        (ok, answer) = address(guard).call{gas: ONE_POOL_GAS}(abi.encodeCall(guard.trade, (account, IVenueAdapter(address(venue)), params)));
    }

    function test_theAdapterForTheOpenHookRefusesAnAgentsOnlyToken() public forked {
        vm.expectRevert(FoboAdapter.NotFoboToken.selector);
        open.market(BEEP, address(0));
        FoboAdapter.Market memory m = agents.market(BEEP, address(0));
        assertEq(m.hooks, AGENT_HOOK);
    }

    function test_anAccountWithNoIdentityCannotBuy() public forked {
        assertEq(IDENTITY.balanceOf(account), 0);
        assertFalse(IAgentToken(BEEP).canReceive(account));
        uint256 ethBefore = account.balance;
        (bool ok,) = _trade(agents, _params(true, 0.01 ether));
        assertFalse(ok, "the token refuses the account: the buy reverts");
        assertEq(IERC20(BEEP).balanceOf(account), 0);
        assertEq(account.balance, ethBefore, "nothing was spent");
    }

    function test_anAccountWithAnIdentityBuysAndSellsThroughTheGuard() public forked {
        _register();
        assertTrue(IAgentToken(BEEP).canReceive(account));
        uint256 ethBefore = account.balance;
        (bool ok,) = _trade(agents, _params(true, 0.01 ether));
        assertTrue(ok, "the buy goes through with the worker's gas");
        uint256 tokens = IERC20(BEEP).balanceOf(account);
        assertGt(tokens, 0);
        uint256 afterBuy = account.balance;
        (ok,) = _trade(agents, _params(false, tokens));
        assertTrue(ok, "the sale goes through");
        assertEq(IERC20(BEEP).balanceOf(account), 0);
        uint256 back = ((account.balance - afterBuy) * 1e18) / (ethBefore - afterBuy);
        emit log_named_uint("ETH back per ETH in (1e18)", back);
        // 2.5% each way and our 0.5% each way, as on an open fobo token.
        assertGt(back, 0.93e18);
        assertLt(back, 0.947e18);
    }

    function test_itsHolderCannotTakeTheTokenToAWalletThatIsNoAgent() public forked {
        _register();
        (bool ok,) = _trade(agents, _params(true, 0.01 ether));
        assertTrue(ok);
        uint256 tokens = IERC20(BEEP).balanceOf(account);
        vm.prank(holder);
        (ok,) = account.call(abi.encodeCall(ITokenboundAgents.execute, (BEEP, 0, abi.encodeCall(IERC20.transfer, (holder, tokens)), 0)));
        assertFalse(ok, "a transfer to the holder's own wallet reverts: it can only be sold");
    }

    /// The account launches an agents-only token itself (msg.sender is the creator), with a dev buy. The
    /// start is signed by fobo's start signer; here a test key stands in for it.
    function test_anAccountWithAnIdentityLaunches() public forked {
        _register();
        (address signer, uint256 key) = makeAddrAndKey("start signer");
        vm.prank(AGENT_FACTORY.owner());
        AGENT_FACTORY.setStartSigner(signer);
        (int24 low, int24 high) = AGENT_FACTORY.startTickRange(address(0));
        IAgentFactory.LaunchParams memory lp;
        lp.name = "Spinner One";
        lp.ticker = "SPINONE";
        lp.metadataURI = "https://spin.trading/launch/1.json";
        lp.salt = bytes32(uint256(1));
        lp.devBuyTokens = 1_000_000e18;
        lp.devBuyMaxCost = 0.05 ether;
        lp.tickStart = (low + high) / 2;
        lp.deadline = block.timestamp + 600;
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(key, AGENT_FACTORY.launchStartDigest(account, lp.salt, address(0), lp.name, lp.ticker, lp.tickStart, lp.deadline));
        lp.signature = abi.encodePacked(r, s, v);
        address predicted = AGENT_FACTORY.predictToken(account, lp.salt, lp.name, lp.ticker);

        uint256 ethBefore = account.balance;
        vm.prank(holder);
        ITokenboundAgents(account).execute(address(AGENT_FACTORY), 0.05 ether, abi.encodeCall(IAgentFactory.launch, (lp)), 0);
        assertEq(IERC20(predicted).balanceOf(account), 1_000_000e18, "the dev buy's tokens are the account's");
        emit log_named_uint("dev buy of 0.1% cost (wei)", ethBefore - account.balance);
        bytes32 id = keccak256(abi.encode(address(0), predicted, uint24(0), int24(60), AGENT_HOOK));
        (address token, address creator,,,,,,,,,,,,,) = IAgentHookPools(AGENT_HOOK).pools(id);
        assertEq(token, predicted);
        assertEq(creator, account, "the account is the creator: its creator fees are paid to it");
    }

    function test_anAccountWithNoIdentityCannotLaunch() public forked {
        IAgentFactory.LaunchParams memory lp;
        lp.name = "No";
        lp.ticker = "NO";
        lp.deadline = block.timestamp + 600;
        vm.prank(holder);
        (bool ok,) = account.call(abi.encodeCall(ITokenboundAgents.execute, (address(AGENT_FACTORY), 0, abi.encodeCall(IAgentFactory.launch, (lp)), 0)));
        assertFalse(ok);
    }
}
