"""Makes a copy of each adapter's fork suite that runs against SpinBotGuardV2 (no predecessor, no co-signer).
Writes test/integration/v2/<name>V2.t.sol. It changes no other file.

    python3 script/make-v2-suites.py            # after a change to one of the suites
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = ROOT + "/test/integration/"
OUT = SRC + "v2/"
FILES = sys.argv[1:] or [
    "UniswapAdapter.t.sol",
    "UpAdapter.t.sol",
    "FoboFork.t.sol",
    "LongFork.t.sol",
    "PairLaunchFork.t.sol",
    "LaunchpadsFork.t.sol",
]
os.makedirs(OUT, exist_ok=True)

HELPER = '''
    /// A trade through the second guard, with no co-signer set: the earlier guard's three values, in its `Trade`.
    function _guardTrade(address account_, IVenueAdapter adapter_, bytes memory params_) internal returns (int256) {
        return guard.trade(SpinBotGuard.Trade(account_, adapter_, params_, 0, 0, ""));
    }
'''

for name in FILES:
    s = open(SRC + name).read()
    # Paths: one folder deeper.
    s = s.replace('from "../../', 'from "../../../').replace('from "./', 'from "../')
    # The guard: the second one, under the first one's name in this file.
    imp = re.search(r'import \{([^}]*)\} from "../../../src/bots/SpinBotGuard.sol";', s)
    assert imp, name
    others = [n.strip() for n in imp.group(1).split(",") if n.strip() and n.strip() != "SpinBotGuard"]
    s = s.replace(
        imp.group(0),
        (f'import {{{", ".join(others)}}} from "../../../src/bots/SpinBotGuard.sol";\n' if others else "")
        + 'import {SpinBotGuardV2 as SpinBotGuard, IGuardState} from "../../../src/bots/SpinBotGuardV2.sol";\n'
        + 'import {IVenueAdapter} from "../../../src/bots/IVenueAdapter.sol";',
    )
    n = len(re.findall(r"new SpinBotGuard\(([^;]*?)\);", s))
    assert n == 1, (name, n)
    s = re.sub(r"new SpinBotGuard\(([^;]*?)\);", r"new SpinBotGuard(\1, IGuardState(address(0)));", s)
    # Its trade takes one value.
    s = s.replace("abi.encodeCall(guard.trade, (account, IVenueAdapter(address(fobo)), params))",
                  'abi.encodeCall(guard.trade, (SpinBotGuard.Trade(account, IVenueAdapter(address(fobo)), params, 0, 0, "")))')
    s = re.sub(r"abi\.encodeCall\(SpinBotGuard\.trade, \(account, (\w+), params\)\)",
               r'abi.encodeCall(SpinBotGuard.trade, (SpinBotGuard.Trade(account, \1, params, 0, 0, "")))', s)
    s = re.sub(r"SpinBotGuard\.Trade\(account, (\w+), params\);", r'SpinBotGuard.Trade(account, \1, params, 0, 0, "");', s)
    s = s.replace("guard.trade(", "_guardTrade(")
    s = s.replace("abi.encodeCall(_guardTrade(", "abi.encodeCall(guard.trade(")
    assert s.count("    SpinBotGuard guard;\n") == 1, name
    s = s.replace("    SpinBotGuard guard;\n", "    SpinBotGuard guard;\n" + HELPER)
    # A name of its own for the suite.
    m = re.search(r"^contract (\w+) is Test", s, re.M)
    assert m, name
    s = s.replace(f"contract {m.group(1)} is Test", f"contract {m.group(1)}V2 is Test")
    s = s.replace(
        "// SPDX-License-Identifier: MIT\n",
        "// SPDX-License-Identifier: MIT\n// Made from test/integration/" + name + " by script/make-v2-suites.py: the same suite, through SpinBotGuardV2\n// with no predecessor and no co-signer. Change the suite there, and make this file again.\n",
        1,
    )
    open(OUT + name.replace(".t.sol", "V2.t.sol"), "w").write(s)
    print("made", name)
