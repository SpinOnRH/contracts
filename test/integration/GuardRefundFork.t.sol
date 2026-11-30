// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SpinBotGuard} from "../../src/bots/SpinBotGuard.sol";
import {IVenueAdapter} from "../../src/bots/IVenueAdapter.sol";
import {UniswapAdapter} from "../../src/bots/adapters/UniswapAdapter.sol";

interface IOwnedTba {
    function owner() external view returns (address);
}

/// What an operator's own address runs when it carries EIP-7702 code: many `trade` calls in one transaction.
contract TradeBatcher {
    /// The guard pays each trade's gas refund to the operator's address.
    receive() external payable {}

    function run(SpinBotGuard guard, address account, IVenueAdapter venue, bytes calldata params, uint256 n) external {
        for (uint256 i; i < n; i++) {
            guard.trade(account, venue, params);
        }
    }
}

/**
 * A measurement, not a rule: what a stolen operator key can take from an enabled account through
 * the deployed guard's gas refunds, outside the owner's limits (ATLAS_AUDIT.md, G-1). The free
 * trade is a sale of one unit of a token the account holds, through the deployed UniswapAdapter.
 * With the chain's own numbers of 30 November 2026: a gas price of 0.02 gwei that a higher bid does
 * not raise (the node gives a contract the base fee), and no parent-chain fee.
 *
 *   RPC_URL=https://rpc.mainnet.chain.robinhood.com forge test --match-contract GuardRefundFork -vv
 */
contract GuardRefundForkTest is Test {
    SpinBotGuard constant GUARD = SpinBotGuard(payable(0xC82694a63cCf7b65d911d2Ad132159f8506d439b));
    UniswapAdapter constant UNISWAP = UniswapAdapter(payable(0x3A6FaD0d90088c92E4947Be2b5a8575d43bD9844));
    IERC20 constant USDG = IERC20(0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168);
    address constant ACCOUNT = 0x0B97bE2c45d0358a1e94205AA1171CE4A748ab1B;
    address constant ARB_GAS_INFO = 0x000000000000000000000000000000000000006C;
    /// The chain's gas price on 30 November 2026.
    uint256 constant GAS_PRICE = 20_000_000;

    address payable operator = payable(makeAddr("a stolen operator key"));
    bool on;

    function setUp() public {
        string memory rpc = vm.envOr("RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc);
        on = true;
        vm.prank(GUARD.admin());
        GUARD.setOperator(operator, true);
        // The owner allows 0.002 ETH a trade and 0.002 ETH a day.
        vm.prank(IOwnedTba(ACCOUNT).owner());
        GUARD.configure(ACCOUNT, SpinBotGuard.Limits(0.002 ether, 0.002 ether, uint64(block.timestamp + 1 days)));
        vm.deal(ACCOUNT, 1 ether);
        vm.deal(operator, 0);
        vm.txGasPrice(GAS_PRICE);
        // An EIP-7702 wallet: the operator's own address runs the batcher's code.
        vm.etch(operator, address(new TradeBatcher()).code);
    }

    function _params(bool buy, uint256 amountIn) internal pure returns (bytes memory) {
        return abi.encode(
            UniswapAdapter.Params(
                false, buy, address(USDG), 100, 0, address(0), address(0), 0, 0, address(0), amountIn, 0
            )
        );
    }

    /// `n` sales of one unit in one transaction: what left the account, what the operator got, the gas used.
    function _batch(uint256 n) internal returns (uint256 left, uint256 got, uint256 gasUsed) {
        uint256 accountBefore = ACCOUNT.balance;
        uint256 operatorBefore = operator.balance;
        uint256 gasBefore = gasleft();
        vm.prank(operator, operator);
        TradeBatcher(operator).run(GUARD, ACCOUNT, UNISWAP, _params(false, 1), n);
        // The transaction's own base cost, and its calldata, are the operator's too.
        gasUsed = gasBefore - gasleft() + 21_000 + 16 * 600;
        left = accountBefore - ACCOUNT.balance;
        got = operator.balance - operatorBefore;
    }

    function test_measure_refundsOutsideTheOwnersLimits() public {
        if (!on) return;
        // One real buy, inside the limits: it uses half of the day's limit and gives the account USDG.
        vm.prank(operator, operator);
        TradeBatcher(operator).run(GUARD, ACCOUNT, UNISWAP, _params(true, 0.001 ether), 1);
        assertGt(USDG.balanceOf(ACCOUNT), 1000);
        // A second buy is over the day's limit: the owner's limits hold for ETH that is spent.
        vm.prank(operator, operator);
        vm.expectRevert(SpinBotGuard.OverDailyLimit.selector);
        TradeBatcher(operator).run(GUARD, ACCOUNT, UNISWAP, _params(true, 0.0015 ether), 1);

        emit log_named_uint("the guard's largest refund, wei", GUARD.maxGasRefund());
        emit log_named_uint("gas price, wei", GAS_PRICE);
        uint256 snapshot = vm.snapshotState();
        uint256[3] memory sizes = [uint256(1), 20, 200];
        for (uint256 i; i < sizes.length; i++) {
            (uint256 left, uint256 got, uint256 gasUsed) = _batch(sizes[i]);
            uint256 cost = gasUsed * GAS_PRICE;
            emit log_named_uint("--- sales of one unit in one transaction", sizes[i]);
            emit log_named_uint("left the account (refunds and fees), wei", left);
            emit log_named_uint("the operator received, wei", got);
            emit log_named_uint("the operator's own gas cost, wei", cost);
            if (got > cost) emit log_named_uint("the operator's gain, wei", got - cost);
            else emit log_named_uint("the operator's loss, wei", cost - got);
            emit log_named_uint("left the account for each sale, wei", left / sizes[i]);
            // The limits do not count it: the day's limit was already used up to a second buy's refusal.
            assertGt(left, 0);
            vm.revertToState(snapshot);
        }
    }

    function test_measure_ifTheChainChargedAParentFee() public {
        if (!on) return;
        vm.prank(operator, operator);
        TradeBatcher(operator).run(GUARD, ACCOUNT, UNISWAP, _params(true, 0.001 ether), 1);
        // Not the chain's state today (its parent-chain fee is zero): what the guard would do if a
        // transaction's parent-chain fee were 0.0005 ETH. The guard reads the whole transaction's fee
        // in every trade of it.
        vm.mockCall(ARB_GAS_INFO, abi.encodeWithSignature("getCurrentTxL1GasFees()"), abi.encode(uint256(0.0005 ether)));
        (uint256 left, uint256 got, uint256 gasUsed) = _batch(20);
        uint256 cost = gasUsed * GAS_PRICE + 0.0005 ether;
        emit log_named_uint("20 sales, a parent fee of 0.0005 ETH paid once: left the account, wei", left);
        emit log_named_uint("the operator received, wei", got);
        emit log_named_uint("the operator's own cost (gas and the fee, once), wei", cost);
        emit log_named_uint("the operator's gain, wei", got - cost);
        assertGt(got, cost);
    }
}
