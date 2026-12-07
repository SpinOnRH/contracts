// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {AdminWithdrawable} from "../src/utils/Withdrawable.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {IPonsFactory} from "../src/bots/adapters/PonsAdapter.sol";
import {
    SpinnerCreatorVaults,
    SpinnerCreatorVault,
    ITorchCreatorRouter,
    ITorchCreatorFactory,
    IPonsCreatorEscrow
} from "../src/bots/SpinnerCreatorVaults.sol";

contract PairToken is ERC20 {
    constructor() ERC20("Pair", "PAIR") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// A token-bound account, as far as a vault reads it: it names its owner.
contract OwnedAccount {
    address public owner;

    constructor(address owner_) {
        owner = owner_;
    }

    receive() external payable {}

    function setOwner(address owner_) external {
        owner = owner_;
    }

    function call(address to, bytes calldata data) external {
        (bool ok, bytes memory ret) = to.call(data);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }
}

/// Pons' escrow, as far as a vault uses it: it holds each recipient's ETH and pair-token fees until a claim.
contract Escrow {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public balanceOfToken;

    function credit(address recipient) external payable {
        balanceOf[recipient] += msg.value;
    }

    function creditToken(address recipient, PairToken token, uint256 amount) external {
        token.mint(address(this), amount);
        balanceOfToken[recipient][address(token)] += amount;
    }

    function claim() external returns (uint256 amount) {
        amount = balanceOf[msg.sender];
        balanceOf[msg.sender] = 0;
        (bool ok,) = msg.sender.call{value: amount}("");
        require(ok);
    }

    function claimToken(address token) external returns (uint256 amount) {
        amount = balanceOfToken[msg.sender][token];
        balanceOfToken[msg.sender][token] = 0;
        PairToken(token).transfer(msg.sender, amount);
    }
}

/// A later implementation: the same vault, with a function for another launchpad.
contract SpinnerCreatorVaultNext is SpinnerCreatorVault {
    constructor(SpinnerCreatorVaults vaults_)
        SpinnerCreatorVault(vaults_, ITorchCreatorRouter(address(0)), ITorchCreatorFactory(address(0)), IPonsFactory(address(0)), IPonsCreatorEscrow(address(0)))
    {}

    function nextLaunchpad() external view returns (address) {
        return account;
    }
}

/// The vaults without the launchpads (the fork tests have them): addresses, the fee, paying on, the implementation.
contract SpinnerCreatorVaultsTest is Test {
    event Upgraded(address indexed implementation);

    SpinnerCreatorVaults vaults;
    address treasury = makeAddr("treasury");
    address account = makeAddr("account");
    address stranger = makeAddr("stranger");

    function setUp() public {
        vaults = new SpinnerCreatorVaults(payable(treasury), 50);
        vaults.setImplementation(address(_implementation()));
    }

    function _implementation() internal returns (SpinnerCreatorVault) {
        return new SpinnerCreatorVault(vaults, ITorchCreatorRouter(address(0)), ITorchCreatorFactory(address(0)), IPonsFactory(address(0)), IPonsCreatorEscrow(address(0)));
    }

    function test_eachAccountHasOneVaultAtAKnownAddressAnyoneCanDeploy() public {
        address predicted = vaults.vaultOf(account);
        assertEq(predicted.code.length, 0);
        vm.prank(stranger);
        assertEq(vaults.deploy(account), predicted);
        assertGt(predicted.code.length, 0);
        assertEq(vaults.deploy(account), predicted, "deploying again is the same vault");
        SpinnerCreatorVault v = SpinnerCreatorVault(payable(predicted));
        assertEq(v.account(), account);
        assertEq(address(v.vaults()), address(vaults));
        assertTrue(vaults.vaultOf(stranger) != predicted, "another account, another vault");
    }

    function test_aVaultIsSetUpOnceAndTheImplementationIsNoAccountsVault() public {
        SpinnerCreatorVault v = SpinnerCreatorVault(payable(vaults.deploy(account)));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        v.initialize(stranger);
        vm.prank(address(vaults));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        v.initialize(stranger);
        assertEq(v.account(), account);
        SpinnerCreatorVault impl = SpinnerCreatorVault(payable(vaults.implementation()));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        impl.initialize(stranger);
        assertEq(impl.account(), address(0));
    }

    function test_theAdminSetsANewImplementationAndEveryVaultRunsItAtTheSameAddress() public {
        address vault = vaults.deploy(account);
        address next = address(new SpinnerCreatorVaultNext(vaults));
        vm.prank(stranger);
        vm.expectRevert(AdminWithdrawable.NotAdmin.selector);
        vaults.setImplementation(next);
        vm.expectRevert(SpinnerCreatorVaults.BadImplementation.selector);
        vaults.setImplementation(stranger);
        address notAVault = address(new PairToken());
        address otherVaults = address(new SpinnerCreatorVaultNext(new SpinnerCreatorVaults(payable(treasury), 50)));
        vm.expectRevert(SpinnerCreatorVaults.BadImplementation.selector);
        vaults.setImplementation(notAVault); // a contract, but no vault
        vm.expectRevert(SpinnerCreatorVaults.BadImplementation.selector);
        vaults.setImplementation(otherVaults); // a vault made for other vaults
        assertEq(SpinnerCreatorVault(payable(vault)).account(), account, "a refused one changes nothing");

        vm.expectEmit(address(vaults));
        emit Upgraded(next);
        vaults.setImplementation(next);
        assertEq(SpinnerCreatorVaultNext(payable(vault)).nextLaunchpad(), account, "the same vault, its account kept, the new function");
        assertEq(vaults.vaultOf(account), vault, "the address does not change");
        assertEq(vaults.deploy(stranger), vaults.vaultOf(stranger), "new vaults run it too");
    }

    function test_noVaultIsDeployedBeforeAnImplementationIsSet() public {
        SpinnerCreatorVaults bare = new SpinnerCreatorVaults(payable(treasury), 50);
        vm.expectRevert();
        bare.deploy(account);
    }

    function test_whatAVaultReceivesIsPaidOnLessTheProtocolsHalfPercent() public {
        SpinnerCreatorVault v = SpinnerCreatorVault(payable(vaults.deploy(account)));
        vm.deal(address(v), 1 ether);
        PairToken pair = new PairToken();
        pair.mint(address(v), 1_000e18);
        vm.startPrank(account);
        v.pay(address(0));
        v.pay(address(pair));
        vm.stopPrank();
        assertEq(treasury.balance, 0.005 ether, "0.5% to the treasury");
        assertEq(account.balance, 0.995 ether, "the rest to the Spinner's account");
        assertEq(pair.balanceOf(treasury), 5e18);
        assertEq(pair.balanceOf(account), 995e18);
        assertEq(address(v).balance, 0);
        vm.prank(account);
        v.pay(address(0)); // nothing left: nothing happens
    }

    function test_onlyTheAccountOrItsOwnerPaysOn() public {
        address holder = makeAddr("holder");
        OwnedAccount owned = new OwnedAccount(holder);
        SpinnerCreatorVault v = SpinnerCreatorVault(payable(vaults.deploy(address(owned))));
        PairToken pair = new PairToken();
        vm.deal(address(v), 3 ether);
        pair.mint(address(v), 1_000e18);

        vm.startPrank(stranger);
        vm.expectRevert(SpinnerCreatorVault.NotAccountOrOwner.selector);
        v.pay(address(0));
        vm.expectRevert(SpinnerCreatorVault.NotAccountOrOwner.selector);
        v.pay(address(pair));
        vm.stopPrank();
        assertEq(address(owned).balance, 0);
        assertEq(address(v).balance, 3 ether, "it waits in the vault");

        vm.prank(holder);
        v.pay(address(0));
        assertEq(address(owned).balance, 2.985 ether, "the owner's call pays the account, never the owner");
        assertEq(holder.balance, 0);
        owned.call(address(v), abi.encodeCall(SpinnerCreatorVault.pay, (address(pair))));
        assertEq(pair.balanceOf(address(owned)), 995e18, "the account's own call pays it too");

        // A new holder of the Spinner is the owner from then on.
        owned.setOwner(stranger);
        vm.deal(address(v), 1 ether);
        vm.prank(holder);
        vm.expectRevert(SpinnerCreatorVault.NotAccountOrOwner.selector);
        v.pay(address(0));
        vm.prank(stranger);
        v.pay(address(0));
        assertEq(address(owned).balance, 2.985 ether + 0.995 ether);
    }

    function test_anyoneClaims_andTheFeesWaitInTheVaultForTheAccountOrItsOwner() public {
        Escrow escrow = new Escrow();
        vaults.setImplementation(
            address(new SpinnerCreatorVault(vaults, ITorchCreatorRouter(address(0)), ITorchCreatorFactory(address(0)), IPonsFactory(address(0)), IPonsCreatorEscrow(address(escrow))))
        );
        address holder = makeAddr("holder");
        OwnedAccount owned = new OwnedAccount(holder);
        SpinnerCreatorVault v = SpinnerCreatorVault(payable(vaults.deploy(address(owned))));
        PairToken pair = new PairToken();
        escrow.credit{value: 2 ether}(address(v));
        escrow.creditToken(address(v), pair, 1_000e18);

        // Another caller's claim brings the fees into the vault and no further.
        vm.startPrank(stranger);
        v.claimPons();
        v.claimPonsToken(address(pair));
        vm.stopPrank();
        assertEq(escrow.balanceOf(address(v)), 0, "claimed from the launchpad");
        assertEq(address(v).balance, 2 ether, "held in the vault");
        assertEq(pair.balanceOf(address(v)), 1_000e18);
        assertEq(address(owned).balance, 0, "the account's balance did not move");
        assertEq(pair.balanceOf(address(owned)), 0);
        assertEq(treasury.balance, 0);

        // The owner's own claim pays on at once: what waits here and what the claim brings.
        escrow.credit{value: 1 ether}(address(v));
        vm.prank(holder);
        v.claimPons();
        assertEq(address(owned).balance, 2.985 ether, "3 ETH less 0.5%");
        assertEq(treasury.balance, 0.015 ether);
        owned.call(address(v), abi.encodeCall(SpinnerCreatorVault.claimPonsToken, (address(pair))));
        assertEq(pair.balanceOf(address(owned)), 995e18, "the account's own claim pays on too");
        assertEq(address(v).balance, 0);
    }

    function test_anAccountThatNamesNoOwnerPaysOnOnlyByItsOwnCall() public {
        // A contract with no `owner()`, and one whose `owner()` returns no address.
        PairToken notAnAccount = new PairToken();
        SpinnerCreatorVault v = SpinnerCreatorVault(payable(vaults.deploy(address(notAnAccount))));
        vm.deal(address(v), 1 ether);
        vm.prank(stranger);
        vm.expectRevert(SpinnerCreatorVault.NotAccountOrOwner.selector);
        v.pay(address(0));
        vm.prank(address(0));
        vm.expectRevert(SpinnerCreatorVault.NotAccountOrOwner.selector);
        v.pay(address(0));
    }

    function test_aVaultTakesEthSentWithAPlainCall() public {
        address v = vaults.deploy(account);
        (bool ok,) = v.call{value: 1 ether}("");
        assertTrue(ok);
        assertEq(v.balance, 1 ether);
    }

    function test_theAdminSetsTheFeeAndTheTreasury_andWithoutATreasuryThereIsNoFee() public {
        vm.prank(stranger);
        vm.expectRevert(AdminWithdrawable.NotAdmin.selector);
        vaults.setFee(100);
        vm.expectRevert(SpinnerCreatorVaults.BadFee.selector);
        vaults.setFee(10_001);
        vaults.setFee(100);
        (uint256 bps, address to) = vaults.feeOf();
        assertEq(bps, 100);
        assertEq(to, treasury);

        vaults.setTreasury(payable(address(0)));
        (bps, to) = vaults.feeOf();
        assertEq(bps, 0);
        SpinnerCreatorVault v = SpinnerCreatorVault(payable(vaults.deploy(account)));
        vm.deal(address(v), 1 ether);
        vm.prank(account);
        v.pay(address(0));
        assertEq(account.balance, 1 ether, "all to the account");
    }

    function test_onlyTheAccountSetsATorchTokensLinks() public {
        SpinnerCreatorVault v = SpinnerCreatorVault(payable(vaults.deploy(account)));
        vm.prank(stranger);
        vm.expectRevert(SpinnerCreatorVault.NotAccount.selector);
        v.setTorchMetadata(address(1), "ipfs://x");
    }
}
