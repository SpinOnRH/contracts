// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IProbeToken {
    function approve(address spender, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

interface IProbeDeposit {
    function deposit(uint256 amount, uint32 destinationDex) external;
}

interface IProbeCoreWriter {
    function sendRawAction(bytes calldata data) external;
}

/**
 * A testnet probe: sends HyperCore the bytes it is given, from a contract's own HyperCore account,
 * to show what HyperCore does with the actions SpinPerpsAccount sends (script/perps-probe.ts).
 * Only its deployer calls it. Not for mainnet.
 */
contract CoreProbe {
    address immutable owner = msg.sender;

    modifier onlyOwner() {
        require(msg.sender == owner);
        _;
    }

    function cores(bytes[] calldata actions) external onlyOwner {
        for (uint256 i = 0; i < actions.length; i++) {
            IProbeCoreWriter(0x3333333333333333333333333333333333333333).sendRawAction(actions[i]);
        }
    }

    function deposit(IProbeToken usdc, address wallet, uint256 amount, uint32 dex) external onlyOwner {
        usdc.approve(wallet, amount);
        IProbeDeposit(wallet).deposit(amount, dex);
    }

    function sweep(IProbeToken token) external onlyOwner {
        token.transfer(owner, token.balanceOf(address(this)));
    }
}
