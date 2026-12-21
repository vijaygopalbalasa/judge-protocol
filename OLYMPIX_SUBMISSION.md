# Olympix pre-audit review: Judge Protocol contracts

## 1. Summary

- Project: Judge Protocol (`judge-protocol`), Foundry project at `contracts/`
- Date: 2026-12-01
- Review level: max (Critical, High, Medium and Low), plus Slither 0.11.6 and Foundry unit tests. Two review rounds: round 1 on the code as found, round 2 after the fixes below.
- Solidity compiler: 0.8.28 (`foundry.toml`, optimizer 200 runs, EVM cancun). Every in-scope file now declares exactly `pragma solidity 0.8.28;`
- Dependencies: OpenZeppelin Contracts v5.7.0, forge-std v1.16.2 (pinned by `contracts/foundry.lock`; fetched with `git submodule update --init`, no tracked file changed)
- Scope: every production Solidity file under `contracts/src` (12 files). Excluded: `contracts/src/mocks`, tests, deploy scripts, `lib/`, vendored code.
- Result: 29 findings (4 from review, 25 from Slither). No Critical or High findings. Fixed 4, Accepted risk 5, False positive 20, Open 0.

### Deployment status (read this first)

**Mainnet stays at the deployed, Sourcify-matched commit `f6148e2` and is not redeployed.** The source in this repository is now ahead of that deployed bytecode, so the Sourcify exact-match link for the deployed Arc `JudgeEvaluator` refers to `f6148e2`, not to the files in this submission. Specifically:

- `JudgeEvaluator.sol` at `f6148e2` is byte-identical to the file as it was before this review (SHA-256 `163bcb84a81f4be027124282f42f06b47b66761887a2fee77415a9b7873af497`, checked with `git show f6148e2:contracts/src/JudgeEvaluator.sol | sha256sum`).
- The reviewed `JudgeEvaluator.sol` now has a different hash (table below), so its compiled bytecode and metadata differ from what is on mainnet.
- One behavior differs from the deployed evaluator: `registerCriteria(jobId, bytes32(0))` reverts with `ZeroCriteria()` in this repository; the deployed contract accepts it and emits an event without binding anything (finding F-03). Everything else changed is documentation, compiler pin or interface declaration.
- Of the 12 reviewed files, `f6148e2` contains only `JudgeEvaluator.sol`, `JudgeAttestor.sol`, `IACP.sol` and `IACPHook.sol`. I did not verify which commits any other deployed contract (arbitrator, reputation hook, BNB router and policy) matches; the same rule applies to them: nothing is redeployed by this change.
- The repository README still describes the deployed contracts as Sourcify exact matches. That remains true of the deployed commit, not of this working tree. The README was not edited (only contracts, tests and this file were in scope).

### Files reviewed

SHA-256 of each file taken with `sha256sum` before any change, and again after the fixes (paths relative to the repository root):

| File | SHA-256 before the review | SHA-256 after the fixes |
|---|---|---|
| `contracts/src/JudgeArbitrator.sol` | `a3cb785b3ec1c0ea5dab63ed8c0c4df73270b8e6699019e886e71614d3af9bd1` | `a37255cd1785f3e7bdcf64600e0b6135e99986e2793b2842f59d1b10d4751173` |
| `contracts/src/JudgeAttestor.sol` | `fb6223cb2c4b3b2961b621f79f868dbb1291a9342aca3361af9a1ce3049de215` | `d26cec8660a1f307f650e19944d83c9d30740ede1c64ff370ee40b2b1daf54d2` |
| `contracts/src/JudgeEvaluator.sol` | `163bcb84a81f4be027124282f42f06b47b66761887a2fee77415a9b7873af497` | `92d98cfbdf9d1d968ca1c808e12662a3afcdc8b74fa1fdc00c2df55eefe38a45` |
| `contracts/src/JudgeEvaluatorBaseLayout.sol` | `2ed9fae661d9cb49931a9f563844710e666b8c4e230b486f10c3e1c058a0e1e1` | `1e383a25f1e3aca5f64d10514a3428dc835b98687b550aedbf9d093a9f5e6fe2` |
| `contracts/src/JudgeReputationHookV2.sol` | `82cd992b918497b3c153a1a8b07cf1ca83757acc893cf9a1e0e30310892ebe95` | `879c233aabb37ee3bad62c9cedd8fdfa9d5a771c4858f83bcb75f3e992b68b77` |
| `contracts/src/bnb/JudgeDeterministicPolicy.sol` | `ca1866ebd44a8128debf99e7a89693f338d4927f82c6eb9875baacc417a172d8` | `a69c08cdc16a8894546eaab10bf6eed284ee7b4d5d2be80e7f1967c57405a298` |
| `contracts/src/bnb/JudgeRouter.sol` | `583009e0201f3f0b5ed5e969d69954a3bb93166bf653ca4d1307012858288d24` | `8243952e47af0370d7cf2ea3d93d304c5313ceadd0cd7b30841e80c6096cd8fc` |
| `contracts/src/interfaces/IACP.sol` | `999e55e4588f4268641b9287fd8ae11086aad268525fb9d213f9da5dd8557f16` | `71dc852942dfc99c7d2a23f061ba18479a1f9d348de7bd81d1cee6b64eb42dab` |
| `contracts/src/interfaces/IACPHook.sol` | `1d442638171f4eeeec5824efcab7bf796016cfe4ae5ca35fcf052bce942cab3c` | `e27011bd7ba7e4bf93c0fa879b3df3ec502378f4ab86b932f642b1811beffd54` |
| `contracts/src/interfaces/IBnbCommerce.sol` | `070956949ce22276c17ad447fc63d4b44757c9ef18cf5470be7705bb0bca6731` | `eabd75f1a400aadf532a7536a7330394a2fdbe8c2a2915636f4c05a78164771e` |
| `contracts/src/interfaces/IBountyAdapter.sol` | `2721f85990663a97b2211713ce1e678c9262849972d326345e0d12f02a18a5df` | `0c365f4f742a4800dbb1f06cccce809d40220a8ef71935462b99b6ce195f1488` |
| `contracts/src/interfaces/IERC8004.sol` | `8140619ff9889359bca9d1c1b5c667c54901822ea8bbbbb4077f2c99839788f9` | `7ff40355d545bbbbdc3a441927009d916e9fa1a496735e8cdf09e8b4f1f6525e` |

### Behavior changes made by the fixes

1. F-03: `registerCriteria(jobId, bytes32(0))` now reverts with the new custom error `ZeroCriteria()` in `JudgeEvaluator` and `JudgeEvaluatorBaseLayout` (it used to succeed, emit `CriteriaRegistered` and bind nothing). The check runs after the caller check and before the write-once check. Registration stays optional, so no job can be stranded by it. This is the only change to runtime behavior.
2. F-22: `JudgeDeterministicPolicy` now inherits `IJudgePolicy` (imported from `bnb/JudgeRouter.sol`); `onSubmitted` and `check` gained `override`. No change to behavior or to the external interface.
3. F-04: `pragma solidity 0.8.28;` replaces `^0.8.20` in all 12 files. Compile-time only.
4. F-02: NatSpec only (guardian documentation, plus one line on `registerCriteria`).

`JudgeEvaluator.sol` and `JudgeEvaluatorBaseLayout.sol` were edited identically and stay line-for-line identical apart from the job read: `judge-service/test/evaluator-layouts.test.js` passes (2 of 2) after the changes.

Files added (tests only): `contracts/test/OlympixReviewEvaluator.t.sol`, `contracts/test/OlympixReviewArbitrator.t.sol`, `contracts/test/OlympixReviewHookPolicy.t.sol`.

## 2. Findings

F-01 and F-02 come from the rule-corpus review (round 1). F-03 and F-04 come from my own read-through of the sources (the two reviewers did not report them). F-05 to F-29 are the Slither results of round 1, in the order Slither reported them. Round 2 (reviewers and Slither re-run) found nothing new. Line numbers are after the fixes.

| ID | Severity | Source | Title | File and line | Status | Fix or reason |
|---|---|---|---|---|---|---|
| F-01 | Low | review | Validation errors carry no context (job id, hashes, timestamps) | `JudgeArbitrator.sol:103-109`, `JudgeEvaluator.sol:106-110`, `JudgeEvaluatorBaseLayout.sol:112-116` | Accepted risk | Adding parameters changes error selectors that the off-chain verifier and service decode; the context is available from the call and its events. |
| F-02 | Low | review | NatSpec said the guardian can "pause + rotate signers"; only the owner rotates | `JudgeEvaluator.sol:138`, `JudgeEvaluatorBaseLayout.sol:144` | Fixed | Comment now says the guardian can pause and unpause, and only the owner rotates signers. |
| F-03 | Low | review | `registerCriteria` accepted `bytes32(0)`: emitted `CriteriaRegistered` but bound nothing | `JudgeEvaluator.sol:171-180`, `JudgeEvaluatorBaseLayout.sol:177-186` | Fixed | Reverts with `ZeroCriteria()` in both files. Tests `test_F03_*` fail before the fix and pass after. |
| F-04 | Informational | review | Floating pragma `^0.8.20` while the project builds with 0.8.28 | all in-scope files, line 2 | Fixed | `pragma solidity 0.8.28;` in all 12 files, matching `foundry.toml`. |
| F-05 | Medium | Slither | `incorrect-equality`: `block.timestamp == 0` in the constructor | `JudgeArbitrator.sol:130` | False positive | Guard for a zero genesis timestamp (0 is the "not a signer" marker); not manipulable. `test_F05`. |
| F-06 | Medium | Slither | `reentrancy-no-eth`: tally updated after the registry call | `JudgeReputationHookV2.sol:208-242` | False positive | Only the escrow can call `afterAction`; the attribution is cleared before the call; the registry call has a fixed gas allowance. `test_F06`. |
| F-07 | Medium | Slither | `unused-return`: `tryRecover` third value ignored | `JudgeArbitrator.sol:155` | False positive | The error code is checked; the ignored value is the error argument. `test_F07`. |
| F-08 | Medium | Slither | `unused-return`: `tryRecover` third value ignored | `bnb/JudgeDeterministicPolicy.sol:166` | False positive | Same as F-07; a bad signature returns PENDING. `test_F08`. |
| F-09 | Low | Slither | `reentrancy-events`: event after `adapter.transferArbitrator` | `JudgeArbitrator.sol:228-234` | False positive | Callable only by `principal`; target is an immutable trusted adapter; `handingBack` is set before the call. `test_F09`. |
| F-10 | Low | Slither | `reentrancy-events`: events after `giveFeedback` | `JudgeReputationHookV2.sol:208-242` | False positive | Event order only; exactly one outcome event per verdict. `test_F10`. |
| F-11 | Low | Slither | `reentrancy-events`: event after `registry.attestOutcome` | `JudgeAttestor.sol:59-84` | False positive | Attestor is stateless and the registry is immutable; replay protection belongs to the registry. `test_F11`. |
| F-12 | Low | Slither | `reentrancy-events`: event after `adapter.acceptArbitrator` | `JudgeArbitrator.sol:219-224` | False positive | Event order only; a failed call rolls back the state change. `test_F12`. |
| F-13 | Low | Slither | `timestamp`: verdict age checks | `bnb/JudgeDeterministicPolicy.sol:153-169` | False positive | One-day window; validator drift of seconds is irrelevant. `test_F13`. |
| F-14 | Low | Slither | `timestamp`: ruling age checks | `JudgeArbitrator.sol:146-166` | False positive | One-day window. `test_F14`. |
| F-15 | Low | Slither | `timestamp`: verdict age checks | `JudgeEvaluator.sol:225-266` | False positive | One-day window. `test_F15`. |
| F-16 | Low | Slither | `timestamp`: constructor activation time | `JudgeArbitrator.sol:123-138` | False positive | Initial signers active from deployment, by design. `test_F16`. |
| F-17 | Low | Slither | `timestamp`: signer activation delay | `JudgeArbitrator.sol:193-196` | False positive | Two-day delay; boundary behavior tested. `test_F17`. |
| F-18 | Low | Slither | `timestamp`: verdict age checks | `JudgeEvaluatorBaseLayout.sol:231-272` | False positive | One-day window. `test_F18`. |
| F-19 | Informational | Slither | `assembly`: `_staticWord` | `JudgeReputationHookV2.sol:186-193` | False positive | Memory-safe, reads one word, gas-capped; short, oversized and failing answers tested. `test_F19`. |
| F-20 | Informational | Slither | `cyclomatic-complexity` (12) in `resolve` | `JudgeArbitrator.sol:146-166` | False positive | Sequential validation checks, each with its own named error; every branch tested. `test_F20`. |
| F-21 | Informational | Slither | `low-level-calls`: `staticcall` in `_jobState` | `JudgeEvaluatorBaseLayout.sol:378-384` | False positive | Needed to decode the 13-field job layout; failure and out-of-range status revert with `UnreadableJob`. `test_F21`. |
| F-22 | Informational | Slither | `missing-inheritance`: policy should inherit `IJudgePolicy` | `bnb/JudgeDeterministicPolicy.sol:27` | Fixed | The policy now inherits `IJudgePolicy`; no behavior change. Slither no longer reports it. `test_F22`. |
| F-23 | Informational | Slither | `naming-convention`: parameter `_guardian` | `JudgeEvaluator.sol:317` | Accepted risk | Cosmetic parameter name; renaming adds churn with no safety effect. |
| F-24 | Informational | Slither | `naming-convention`: `DOMAIN_SEPARATOR()` | `JudgeEvaluatorBaseLayout.sol:351` | False positive | Standard EIP-712 / EIP-2612 name that tooling expects. `test_F24`. |
| F-25 | Informational | Slither | `naming-convention`: `DOMAIN_SEPARATOR()` | `JudgeEvaluator.sol:345` | False positive | Same as F-24. `test_F25`. |
| F-26 | Informational | Slither | `naming-convention`: parameter `_paused` | `JudgeEvaluatorBaseLayout.sol:318` | Accepted risk | Cosmetic parameter name; renaming adds churn with no safety effect. |
| F-27 | Informational | Slither | `naming-convention`: parameter `_paused` | `JudgeEvaluator.sol:312` | Accepted risk | Cosmetic parameter name; renaming adds churn with no safety effect. |
| F-28 | Informational | Slither | `naming-convention`: `DOMAIN_SEPARATOR()` | `JudgeAttestor.sol:86` | False positive | Same as F-24. `test_F28`. |
| F-29 | Informational | Slither | `naming-convention`: parameter `_guardian` | `JudgeEvaluatorBaseLayout.sol:323` | Accepted risk | Cosmetic parameter name; renaming adds churn with no safety effect. |

Totals by severity: Critical 0, High 0, Medium 4 (F-05 to F-08), Low 13 (F-01 to F-03 and F-09 to F-18), Informational 12 (F-04 and F-19 to F-29), 29 in total.

Totals by status: Fixed 4 (F-02, F-03, F-04, F-22), Accepted risk 5 (F-01, F-23, F-26, F-27, F-29), False positive 20, Open 0.

Slither re-run after the fixes: 24 results (25 before). The only difference is F-22, which is gone. No new findings.

## 3. Tests

Commands, run from `judge-protocol/contracts` unless noted:

```
forge test --offline
slither . --filter-paths "lib/|test/|script/|src/mocks/|vendor/" --exclude-dependencies
node --test judge-service/test/evaluator-layouts.test.js     (from judge-protocol/)
```

Result of `forge test --offline` after the fixes: 283 passed, 0 failed, 242 skipped (24 test suites, 525 tests). The skipped tests are the live-chain fork and conformance-target tests (`ArcMainnetFork`, `ArcBountyDisputeFork`, `ArcBountyTestnetFork`, `JudgeOnBnbKernelFork`, and the deployed-target suites in `conformance/Targets.t.sol`). They report "skipped" because no RPC URL variable (for example `ARC_MAINNET_RPC`, `BSC_TESTNET_RPC`) is set in this sandbox; they were not run. Before the review the same command gave 251 passed, 0 failed, 242 skipped; the 32 new tests account for the difference. The twin-file check `evaluator-layouts.test.js` passes 2 of 2.

New test files (32 tests, all passing):

| Test file | Tests | Finding IDs covered |
|---|---|---|
| `contracts/test/OlympixReviewEvaluator.t.sol` | 17 | F-01, F-02, F-03, F-11, F-15, F-18, F-21, F-23, F-24, F-25, F-26, F-27, F-28, F-29 |
| `contracts/test/OlympixReviewArbitrator.t.sol` | 9 | F-01, F-05, F-07, F-09, F-12, F-14, F-16, F-17, F-20 |
| `contracts/test/OlympixReviewHookPolicy.t.sol` | 6 | F-06, F-08, F-10, F-13, F-19, F-22 |

Every test name starts with its finding ID (for example `test_F03_evaluatorRegisterCriteriaRevertsOnZero`).

- F-03 (fail before, pass after): the three `test_F03_*` tests were run against the unfixed source first. `test_F03_evaluatorRegisterCriteriaRevertsOnZero` and `test_F03_baseLayoutRegisterCriteriaRevertsOnZero` failed with "next call did not revert as expected"; `test_F03_zeroCheckComesAfterTheCallerCheck` passed (it guards the order of the checks). After the fix all three pass.
- F-22: `test_F22_policyImplementsTheRouterInterface` assigns the policy to an `IJudgePolicy` variable, which compiles only because the policy now inherits the interface, and checks the calls through the interface.
- F-02 and F-04 are comment and compiler-pin changes with no runtime effect. F-02's test checks the facts the comment now states (the guardian can pause, cannot rotate signers). F-04 is checked by the build (solc 0.8.28 compiles every file) and by `grep "^pragma" contracts/src` showing `pragma solidity 0.8.28;` in all 12 files.
- Tests for accepted risks (F-01, F-23, F-26, F-27, F-29) pin the current behavior, so any later change is a deliberate test change.

The existing 251 tests were not modified.

## 4. Open items

None. Every finding is Fixed, Accepted risk or False positive.

Accepted risks, with the reason and what remains:

| ID | Risk in plain language | Reason accepted |
|---|---|---|
| F-01 | When a verdict or ruling is refused, the error names the failed rule but carries no job id, hashes or timestamps. Operators rebuild the context from the transaction. No funds or authorization are affected. | Adding parameters changes error selectors that the off-chain verifier and service decode; the context is available from the call and its events. |
| F-23, F-26, F-27, F-29 | Parameter names `_guardian` and `_paused` do not follow mixedCase. Cosmetic; selectors and behavior are unaffected (tested). | Renaming adds churn with no safety effect. |

Remaining caveats for the Olympix intake:

- The deployed Arc contracts are at commit `f6148e2` and were not redeployed; the submitted source is ahead of them by the changes listed in section 1. In particular, the deployed `JudgeEvaluator` still accepts a zero criteria hash (F-03).
- Not covered by this review: the escrow contracts, ERC-8004 registries, ArcBounty `BountyAdapter` and ERC-8412 registry the Judge contracts call (treated as trusted, documented dependencies), the off-chain judge service that signs verdicts, and signer key custody. The review is best-effort and does not replace the independent Olympix audit.

## 5. Audit Provenance

Rows copied exactly as each reviewer produced them, except that an empty cell's dash is written as a hyphen (this repository allows no em dashes). Round 1 reviewed the code as found; round 2 reviewed the code after the fixes.

Round 1 (before the fixes):

| Subagent | Dispatched | Files audited | Corpus rules cited |
|---|---|---|---|---|
| solidity-auditor | yes | 12 | custom-error-context-parameters, inaccurate-natspec-documentation |

| Subagent | Dispatched | Files audited | Corpus rules cited |
|---|---|---|---|
| functional-auditor | yes | 12 | - |

Round 2 (after the fixes):

| Subagent | Dispatched | Files audited | Corpus rules cited |
|---|---|---|---|
| solidity-auditor | yes | 12 | none |

| Subagent | Dispatched | Files audited | Corpus rules cited |
|---|---|---|---|
| functional-auditor | yes | 12 | - |
