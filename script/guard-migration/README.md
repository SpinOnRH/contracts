# The test of the move to SpinBotGuardV2

`test/integration/GuardMigrationFork.t.sol` is made from the chain's state at one block:

    node script/guard-migration/read-live.mjs /tmp/live.json
    node script/guard-migration/make-test.mjs /tmp/live.json script/guard-migration/GuardMigrationFork.template.sol.txt test/integration/GuardMigrationFork.t.sol
    forge test --match-path test/integration/GuardMigrationFork.t.sol -vv

`read-live.mjs` reads every Spinner's account, which of them permit the deployed guard, their limits
and the day's count, and (from the guard's `Traded` events) each route an account holds a credit on.
`make-test.mjs` writes the block, the ids and the holdings into the template. Run both again before
a deployment, so that the test moves the accounts as they are then.
