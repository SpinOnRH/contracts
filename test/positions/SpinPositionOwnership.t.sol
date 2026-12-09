// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20 as OZIERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

import {SpinPositions, IERC6551RegistryView} from "../../src/positions/SpinPositions.sol";
import {SpinPosition} from "../../src/positions/SpinPosition.sol";
import {MorphoVaultAdapter, IERC4626Vault} from "../../src/positions/adapters/MorphoVaultAdapter.sol";
import {MockUSDG, MockVault} from "./SpinPosition.t.sol";

/// A collection, as far as the positions read it: `ownerOf` reverts for a token that does not exist.
contract Collection {
    mapping(uint256 => address) internal _owner;
    mapping(uint256 => bool) public isActive;

    function set(uint256 id, address owner, bool active) external {
        _owner[id] = owner;
        isActive[id] = active;
    }

    function ownerOf(uint256 id) external view returns (address owner) {
        owner = _owner[id];
        require(owner != address(0), "no token");
    }
}

/// A token contract whose `ownerOf` uses all the gas it is given.
contract GasBurner {
    function ownerOf(uint256) external view returns (address) {
        uint256 i;
        while (gasleft() > 0) i++;
        return address(uint160(i));
    }
}

/// Token contracts whose `ownerOf` answers with something that is not one address.
contract WrongAnswers {
    address immutable realOwner;

    constructor(address realOwner_) {
        realOwner = realOwner_;
    }

    fallback() external {
        uint256 id = abi.decode(msg.data[4:], (uint256));
        address owner = realOwner;
        assembly {
            // Token 1: one byte. Token 2: a word that is no address. Token 3: nothing. Token 4: a megabyte.
            // Token 5: its owner, and more bytes after it.
            switch id
            case 1 { return(0, 1) }
            case 2 {
                mstore(0, not(0))
                return(0, 32)
            }
            case 3 { return(0, 0) }
            case 4 { return(0, 1048576) }
            default {
                mstore(0, owner)
                return(0, 96)
            }
        }
    }
}

/// An ERC-6551 registry, as far as the positions read it: one address per implementation, salt, chain, collection and token.
contract Registry is IERC6551RegistryView {
    function account(address implementation, bytes32 salt, uint256 chainId, address tokenContract, uint256 tokenId)
        external
        pure
        returns (address)
    {
        return address(uint160(uint256(keccak256(abi.encode(implementation, salt, chainId, tokenContract, tokenId)))));
    }
}

/// Who owns a position, who can create one, and what the holder's settings stop.
contract SpinPositionOwnershipTest is Test {
    uint256 constant ID = 7;
    uint256 constant E6 = 1e6;
    uint256 constant STABLE = 1 << 1;
    address constant IMPL = address(0xacc);

    MockUSDG usdg;
    MockVault vault;
    Collection spinners;
    Registry registry;
    SpinPositions positions;
    MorphoVaultAdapter stable;
    SpinPosition position;

    address admin = makeAddr("admin");
    address treasury = makeAddr("treasury");
    address operator = makeAddr("operator");
    address holder = makeAddr("holder");
    address buyer = makeAddr("buyer");
    address stranger = makeAddr("stranger");
    address account;

    function setUp() public {
        usdg = new MockUSDG();
        vault = new MockVault(OZIERC20(address(usdg)));
        spinners = new Collection();
        spinners.set(ID, holder, true);
        registry = new Registry();
        vm.etch(IMPL, hex"00");

        positions = new SpinPositions(registry, IMPL, address(spinners), address(usdg), admin, treasury, 500, 1 gwei, 0.001 ether, 110_000, 80_000);
        stable = new MorphoVaultAdapter(IERC4626Vault(address(vault)));
        vm.startPrank(admin);
        positions.setOperator(operator, true);
        positions.setVenue(address(stable), 1);
        vm.stopPrank();

        account = _account(address(spinners), ID);
        position = positions.create(ID);
        vm.prank(account);
        position.configure(STABLE, uint64(block.timestamp + 30 days), type(uint256).max);
        usdg.mint(address(position), 1_000 * E6);
        vm.deal(address(position), 0.002 ether);
    }

    // ── Helpers ─────────────────────────────────────────────────────────

    /// The token-bound account of `collection`'s `id`, with an ERC-6551 account's code.
    function _account(address collection, uint256 id) internal returns (address a) {
        a = registry.account(IMPL, bytes32(0), block.chainid, collection, id);
        vm.etch(
            a,
            abi.encodePacked(
                hex"363d3d373d3d3d363d73", IMPL, hex"5af43d82803e903d91602b57fd5bf3", abi.encode(bytes32(0), block.chainid, collection, id)
            )
        );
    }

    function _jobs(uint256 id, SpinPosition.Kind kind, MorphoVaultAdapter.Action action, uint256 amount)
        internal
        view
        returns (SpinPositions.Job[] memory jobs)
    {
        jobs = new SpinPositions.Job[](1);
        jobs[0] = SpinPositions.Job(id, kind, address(stable), abi.encode(action, amount));
    }

    function _run(uint256 id, SpinPosition.Kind kind, MorphoVaultAdapter.Action action, uint256 amount) internal returns (bool) {
        vm.prank(operator);
        return positions.run(_jobs(id, kind, action, amount))[0];
    }

    /// Runs one job and returns the revert reason it failed with (empty if it went through).
    function _reason(MorphoVaultAdapter.Action action, uint256 amount) internal returns (bytes4) {
        vm.recordLogs();
        if (_run(ID, SpinPosition.Kind.Manage, action, amount)) return bytes4(0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = logs.length; i > 0; i--) {
            if (logs[i - 1].topics[0] != keccak256("JobFailed(uint256,uint256,bytes)")) continue;
            (, bytes memory reason) = abi.decode(logs[i - 1].data, (uint256, bytes));
            return bytes4(reason);
        }
        return bytes4(0);
    }

    function _in(uint256 amount) internal {
        assertTrue(_run(ID, SpinPosition.Kind.Manage, MorphoVaultAdapter.Action.In, amount), "in");
    }

    function _out() internal {
        assertTrue(_run(ID, SpinPosition.Kind.Manage, MorphoVaultAdapter.Action.Out, 0), "out");
    }

    function _escape() internal {
        vm.prank(account);
        position.requestEscape();
        vm.warp(block.timestamp + 7 days);
        vm.prank(account);
        position.escape(account, 0, "");
    }

    // ── Who can create a position, and where ────────────────────────────

    function test_aPositionNeedsATokenThatExists() public {
        vm.expectRevert(SpinPositions.NoSuchToken.selector);
        positions.create(999);
        // The numbers a later generation's address is made from are no token ids.
        vm.startPrank(stranger);
        vm.expectRevert(SpinPositions.NoSuchToken.selector);
        positions.create(uint256(keccak256(abi.encode(address(spinners), ID, uint256(1)))));
        vm.expectRevert(SpinPositions.NoSuchToken.selector);
        positions.create(uint256(keccak256(abi.encode(ID, uint256(1)))));
        vm.stopPrank();
        assertEq(positions.positionAt(ID, 1).code.length, 0, "the next generation's address is still free");
    }

    function test_noTokenIdReachesAnotherSpinnersNextAddress() public {
        // A collection could hold a token whose id is the hash another position's address is made from.
        uint256 odd = uint256(keccak256(abi.encode(address(spinners), ID, uint256(1))));
        spinners.set(odd, stranger, true);
        vm.prank(stranger);
        SpinPosition theirs = positions.create(odd);
        assertTrue(address(theirs) != positions.positionAt(ID, 1), "its position is its own address");
        assertEq(theirs.tokenId(), odd);
        assertEq(positions.positionAt(ID, 1).code.length, 0);
    }

    function test_afterAnEscapeTheHoldersNextPositionWorks() public {
        address next = positions.positionAt(ID, 1);
        _escape();
        assertEq(positions.generation(ID), 1);
        assertEq(positions.positionOf(ID), next);
        vm.prank(stranger);
        SpinPosition fresh = positions.create(ID);
        assertEq(address(fresh), next);
        assertEq(fresh.owner(), account, "owned by the same Spinner's account");
        assertEq(fresh.tokenId(), ID);
        assertEq(fresh.collection(), address(spinners));

        usdg.mint(address(fresh), 100 * E6);
        vm.deal(address(fresh), 0.002 ether);
        vm.startPrank(account);
        fresh.configure(STABLE, uint64(block.timestamp + 30 days), type(uint256).max);
        vm.stopPrank();
        assertTrue(_run(ID, SpinPosition.Kind.Manage, MorphoVaultAdapter.Action.In, 100 * E6), "operators run it");
        vm.prank(account);
        fresh.withdraw(address(stable), 1e18, "");
        assertEq(usdg.balanceOf(account), 100 * E6, "and the holder takes it all back");
    }

    // ── A new collection ────────────────────────────────────────────────

    function test_aNewCollectionLeavesEveryPositionWithItsOwner() public {
        _in(600 * E6);
        Collection next = new Collection();
        next.set(ID, buyer, true);
        address nextAccount = _account(address(next), ID);
        vm.prank(admin);
        positions.setCollection(address(next));

        assertEq(position.owner(), account, "the position is still the first collection's Spinner's");
        assertEq(position.collection(), address(spinners));
        vm.startPrank(nextAccount);
        vm.expectRevert(SpinPosition.NotOwner.selector);
        position.withdraw(address(stable), 1e18, "");
        vm.expectRevert(SpinPosition.NotOwner.selector);
        position.configure(STABLE, uint64(block.timestamp + 30 days), type(uint256).max);
        vm.expectRevert(SpinPosition.NotOwner.selector);
        position.requestEscape();
        vm.expectRevert(SpinPosition.NotOwner.selector);
        position.withdrawToken(address(usdg), 1);
        vm.stopPrank();

        // The first holder keeps every way out.
        vm.prank(account);
        position.withdraw(address(stable), 1e18, "");
        assertEq(usdg.balanceOf(account), 1_000 * E6);
        assertEq(usdg.balanceOf(nextAccount), 0);

        // The new collection's Spinner of the same id has a position of its own.
        assertTrue(positions.positionOf(ID) != address(position));
        assertEq(positions.positionIn(address(spinners), ID), address(position));
        SpinPosition theirs = positions.create(ID);
        assertEq(theirs.owner(), nextAccount);
        assertEq(theirs.collection(), address(next));
    }

    function test_operatorsRunTheSetCollectionsPositions() public {
        _in(600 * E6);
        Collection next = new Collection();
        next.set(ID, buyer, true);
        vm.prank(admin);
        positions.setCollection(address(next));
        // The job names a token id: it is the set collection's, whose position is not created.
        assertFalse(_run(ID, SpinPosition.Kind.Manage, MorphoVaultAdapter.Action.Out, 0));
        assertEq(position.venue(), address(stable), "the first collection's position was not touched");
        // Set back, operators run it again.
        vm.prank(admin);
        positions.setCollection(address(spinners));
        _out();
    }

    function test_anEscapeAfterANewCollectionRetiresItsOwnCollectionsPosition() public {
        Collection next = new Collection();
        next.set(ID, buyer, true);
        vm.prank(admin);
        positions.setCollection(address(next));
        SpinPosition theirs = positions.create(ID);
        _escape();
        assertTrue(position.retired());
        assertEq(positions.positionOf(ID), address(theirs), "the set collection's position is not retired by it");
        assertEq(positions.generation(ID), 0);
        vm.prank(admin);
        positions.setCollection(address(spinners));
        assertEq(positions.generation(ID), 1, "the first collection's Spinner moved to its next position");
    }

    function test_onlyAPositionRetiresItself() public {
        vm.prank(stranger);
        vm.expectRevert(SpinPositions.NotPosition.selector);
        positions.retire(address(spinners), ID);
        // A position cannot retire another collection's or another Spinner's.
        spinners.set(8, holder, true);
        vm.startPrank(address(position));
        vm.expectRevert(SpinPositions.NotPosition.selector);
        positions.retire(address(spinners), 8);
        vm.expectRevert(SpinPositions.NotPosition.selector);
        positions.retire(stranger, ID);
        vm.stopPrank();
    }

    // ── The holder's loss limit ─────────────────────────────────────────

    function test_aboveTheHoldersLossLimitOperatorsOnlyTakeTheBalanceOut() public {
        vm.prank(account);
        position.configure(STABLE, uint64(block.timestamp + 30 days), 150 * E6);
        assertEq(position.maxLoss(), 150 * E6);

        _in(1_000 * E6);
        usdg.burn(address(vault), 100 * E6);
        _out();
        assertEq(position.lossCarry(), 100 * E6);
        _in(900 * E6); // at the limit or under it: operators go on
        usdg.burn(address(vault), 100 * E6);
        _out(); // an exit is never stopped
        assertEq(position.lossCarry(), 200 * E6);

        assertEq(_reason(MorphoVaultAdapter.Action.In, 100 * E6), SpinPosition.OverLossLimit.selector);
        assertEq(usdg.balanceOf(address(position)), 800 * E6, "nothing went in");

        // The holder takes money out as before, or sets a new limit and operators go on.
        vm.prank(account);
        position.withdraw(address(0), 0.5e18, "");
        assertEq(usdg.balanceOf(account), 400 * E6);
        vm.prank(account);
        position.configure(STABLE, uint64(block.timestamp + 30 days), 500 * E6);
        _in(400 * E6);
    }

    function test_theLossLimitStopsNoExitAndNoHarvest() public {
        _in(1_000 * E6);
        usdg.burn(address(vault), 300 * E6);
        _out();
        _in(700 * E6);
        // The limit is lowered under the loss while the balance is in a venue.
        vm.prank(account);
        position.configure(STABLE, uint64(block.timestamp + 30 days), 0);
        usdg.mint(address(vault), 50 * E6);
        assertTrue(_run(ID, SpinPosition.Kind.Harvest, MorphoVaultAdapter.Action.Harvest, 0), "a harvest runs");
        _out();
        assertEq(position.venue(), address(0));
        assertEq(_reason(MorphoVaultAdapter.Action.In, 100 * E6), SpinPosition.OverLossLimit.selector);
    }

    function test_aLossLimitOfZeroStopsOperatorsAtTheFirstLoss() public {
        vm.prank(account);
        position.configure(STABLE, uint64(block.timestamp + 30 days), 0);
        _in(1_000 * E6);
        _out();
        _in(1_000 * E6); // no loss: no stop
        usdg.burn(address(vault), 1 * E6);
        _out();
        assertEq(_reason(MorphoVaultAdapter.Action.In, 100 * E6), SpinPosition.OverLossLimit.selector);
    }

    // ── The root holder ─────────────────────────────────────────────────

    function test_aSpinnerHeldByAnotherSpinnerFollowsTheHolderAtTheTop() public {
        // Spinner 3 is the holder's; Spinner 7 is in Spinner 3's account.
        spinners.set(3, holder, true);
        address parent = _account(address(spinners), 3);
        spinners.set(ID, parent, true);
        assertEq(positions.rootHolder(address(spinners), ID), holder);
        vm.prank(account);
        position.configure(STABLE, uint64(block.timestamp + 30 days), type(uint256).max);
        assertEq(position.configuredBy(), holder);
        _in(500 * E6);

        // Spinner 3 is sold. Spinner 7 did not move, and is still active.
        spinners.set(3, buyer, true);
        assertTrue(spinners.isActive(ID));
        assertEq(positions.rootHolder(address(spinners), ID), buyer);
        assertEq(_reason(MorphoVaultAdapter.Action.Out, 0), SpinPosition.NotEnabled.selector);
        assertEq(position.venue(), address(stable), "operators stopped on the seller's settings");

        // The buyer, through the accounts, takes it out or sets operators on again.
        vm.prank(account);
        position.configure(STABLE, uint64(block.timestamp + 30 days), type(uint256).max);
        assertEq(position.configuredBy(), buyer);
        _out();
    }

    function test_theRootHolderOfAPlainlyHeldSpinnerIsItsOwner() public {
        assertEq(positions.rootHolder(address(spinners), ID), holder);
        assertEq(position.configuredBy(), holder);
        // An owner with code that is no account of this registry is the root holder itself.
        Collection other = new Collection();
        spinners.set(ID, address(other), true);
        assertEq(positions.rootHolder(address(spinners), ID), address(other));
        // An account-shaped owner whose address the registry does not give is too.
        address fake = makeAddr("fake");
        vm.etch(
            fake,
            abi.encodePacked(hex"363d3d373d3d3d363d73", IMPL, hex"5af43d82803e903d91602b57fd5bf3", abi.encode(bytes32(0), block.chainid, address(spinners), uint256(3)))
        );
        spinners.set(ID, fake, true);
        assertEq(positions.rootHolder(address(spinners), ID), fake);
        assertEq(positions.rootHolder(address(spinners), 999), address(0), "no token: no holder");
    }

    /// Puts Spinner `id` in the Tokenbound account of `token` number `tokenId`.
    function _nest(uint256 id, address token, uint256 tokenId) internal {
        spinners.set(id, _account(token, tokenId), true);
    }

    function test_aTokenWhoseOwnerOfUsesAllItsGasHasNoRootHolder() public {
        // The holder keeps their Spinner in the account of a token of their own, whose contract burns gas.
        _nest(ID, address(new GasBurner()), 1);
        uint256 gasBefore = gasleft();
        address root = positions.rootHolder(address(spinners), ID);
        uint256 used = gasBefore - gasleft();
        assertEq(root, address(0), "no holder");
        assertLt(used, 130_000, "one capped call, and little more");
        assertGt(used, 100_000, "the call got its whole allowance");
        // Operators are off, and the account's own way out does not ask.
        assertEq(_reason(MorphoVaultAdapter.Action.In, 100 * E6), SpinPosition.NotEnabled.selector);
        vm.prank(account);
        position.withdraw(address(0), 1e18, "");
        assertEq(usdg.balanceOf(account), 1_000 * E6);
    }

    function test_anOwnerOfThatDoesNotAnswerWithOneAddressHasNoRootHolder() public {
        WrongAnswers odd = new WrongAnswers(holder);
        for (uint256 tokenId = 1; tokenId <= 4; tokenId++) {
            _nest(ID, address(odd), tokenId);
            uint256 gasBefore = gasleft();
            assertEq(positions.rootHolder(address(spinners), ID), address(0), "no holder");
            assertLt(gasBefore - gasleft(), 130_000, "a long answer is not copied");
        }
        // An answer that starts with one address is that address, whatever follows it.
        _nest(ID, address(odd), 5);
        assertEq(positions.rootHolder(address(spinners), ID), holder);
    }

    function test_aBatchRunsTheJobsAfterOneWhoseOwnerOfUsesAllItsGas() public {
        // A second holder's position, with nothing wrong.
        address honest = makeAddr("honest");
        spinners.set(8, honest, true);
        SpinPosition other = positions.create(8);
        vm.prank(_account(address(spinners), 8));
        other.configure(STABLE, uint64(block.timestamp + 30 days), type(uint256).max);
        usdg.mint(address(other), 1_000 * E6);
        vm.deal(address(other), 0.002 ether);

        // The first position's Spinner moves into the account of a token whose contract burns gas.
        _nest(ID, address(new GasBurner()), 1);
        SpinPositions.Job[] memory jobs = new SpinPositions.Job[](2);
        jobs[0] = SpinPositions.Job(ID, SpinPosition.Kind.Manage, address(stable), abi.encode(MorphoVaultAdapter.Action.In, 100 * E6));
        jobs[1] = SpinPositions.Job(8, SpinPosition.Kind.Manage, address(stable), abi.encode(MorphoVaultAdapter.Action.In, 100 * E6));
        vm.prank(operator);
        uint256 gasBefore = gasleft();
        // The gas limit that the same batch ran out of before the limit on `ownerOf`.
        bool[] memory ok = positions.run{gas: 1_000_000}(jobs);
        uint256 used = gasBefore - gasleft();
        assertFalse(ok[0], "the job of the Spinner with no holder is skipped");
        assertTrue(ok[1], "and the next job runs");
        assertEq(other.venue(), address(stable));
        // The skipped job cost two capped calls (the job, and its charge), not the batch.
        assertLt(used, 700_000);
    }

    function test_aSpinnerWhoseOwnershipLeavesThisChainHasNoRootHolder() public {
        // Its owner is the account of a token on another chain.
        address elsewhere = registry.account(IMPL, bytes32(0), 1, address(spinners), 3);
        vm.etch(
            elsewhere,
            abi.encodePacked(hex"363d3d373d3d3d363d73", IMPL, hex"5af43d82803e903d91602b57fd5bf3", abi.encode(bytes32(0), uint256(1), address(spinners), uint256(3)))
        );
        spinners.set(ID, elsewhere, true);
        assertEq(positions.rootHolder(address(spinners), ID), address(0));
        vm.prank(account);
        vm.expectRevert(SpinPosition.NoHolder.selector);
        position.configure(STABLE, uint64(block.timestamp + 30 days), type(uint256).max);
        // Operators are off: the settings were another holder's.
        assertEq(_reason(MorphoVaultAdapter.Action.In, 100 * E6), SpinPosition.NotEnabled.selector);
        // The account's own ways out do not ask who the root holder is.
        vm.prank(account);
        position.withdraw(address(0), 1e18, "");
        assertEq(usdg.balanceOf(account), 1_000 * E6);
    }

    // ── Escapes ─────────────────────────────────────────────────────────

    function test_failedExitsLeaveTheFloatOneFullRefundWhileAnEscapeWaits() public {
        _in(1_000 * E6);
        vm.deal(address(position), 0.0015 ether); // maxGasRefund is 0.001
        vm.prank(account);
        position.requestEscape();
        vm.mockCallRevert(address(vault), abi.encodeWithSelector(IERC4626.redeem.selector), "stuck");
        vm.txGasPrice(1 gwei);
        for (uint256 i; i < 40; i++) {
            assertFalse(_run(ID, SpinPosition.Kind.Manage, MorphoVaultAdapter.Action.Out, 0));
        }
        assertLt(address(position).balance, 0.0015 ether, "failed exits paid their gas while the float could spare it");
        assertGe(address(position).balance, 0.001 ether, "and never from the refund the exit itself may need");

        vm.clearMockedCalls();
        uint256 before = operator.balance;
        _out();
        assertGt(operator.balance, before, "the exit that works is refunded");
        assertEq(position.venue(), address(0));
    }

    function test_aRetiredPositionsLaterEscapesNeedNoRequest() public {
        _escape();
        assertTrue(position.retired());
        assertEq(position.escapeAt(), 0);
        // Two more calls at once: what one call could not finish needs no second wait.
        vm.startPrank(account);
        position.escape(address(usdg), 0, abi.encodeCall(OZIERC20.transfer, (account, 400 * E6)));
        position.escape(address(usdg), 0, abi.encodeCall(OZIERC20.transfer, (account, 600 * E6)));
        vm.stopPrank();
        assertEq(usdg.balanceOf(account), 1_000 * E6);
        // Only the owner, as before.
        vm.prank(stranger);
        vm.expectRevert(SpinPosition.NotOwner.selector);
        position.escape(address(usdg), 0, "");
    }

    function test_aPositionInUseStillWaitsForItsEscape() public {
        vm.startPrank(account);
        vm.expectRevert(SpinPosition.EscapeNotOpen.selector);
        position.escape(account, 0, "");
        position.requestEscape();
        vm.warp(block.timestamp + 7 days - 1);
        vm.expectRevert(SpinPosition.EscapeNotOpen.selector);
        position.escape(account, 0, "");
        vm.stopPrank();
    }

    // ── The admin's settings ────────────────────────────────────────────

    function test_theAdminsSettingsHaveNoCeilingButTheWhole() public {
        vm.startPrank(admin);
        positions.setGasCaps(type(uint256).max, type(uint256).max);
        assertEq(positions.maxGasPrice(), type(uint256).max);
        assertEq(positions.maxGasRefund(), type(uint256).max);
        positions.setGasOverhead(type(uint32).max, type(uint32).max);
        assertEq(positions.gasOverhead(), type(uint32).max);
        positions.setVenue(address(stable), type(uint8).max);
        positions.setFee(10_000);
        vm.expectRevert(SpinPositions.FeeTooHigh.selector);
        positions.setFee(10_001);
        positions.setTreasury(stranger);
        positions.setPaused(true);
        positions.setPaused(false);
        positions.setOperator(stranger, true);
        positions.setCollection(stranger);
        positions.setAdmin(stranger);
        vm.stopPrank();
        assertEq(positions.admin(), stranger);
    }
}
