# Response to the Olympix BugPoCer Lite scan

Scan: BugPoCer Lite full scan of commit `f0d67bc` (branch `olympix-arc-studio-review`), run 2026-12-08 and
sponsored by Arc through the Canteen x Olympix program. It reported 19 findings, grouped into 10 issues (8 Medium,
11 Low), plus mutation testing (69%, 258 of 376 mutants killed).

Fixes are on branch `olympix-findings`:

- `57e3e39`: BNB policy and router.
- `44aceba`: the Arc evaluators, the arbitrator and the reputation hook.
- `d37b137`: new tests for the mutants that survived (`contracts/test/MutationKills.t.sol`).

For every fix, I first ran the new test against the code with that fix taken out, to see the test fail. The full
suite passes, and so do the fork suites against Arc mainnet, Arc testnet, Base and the real BNB testnet kernel.

**Deployed contracts are unchanged.** The only mainnet contract is `JudgeEvaluator` on Arc, deployed from
`f6148e2`. It is not upgradeable, and these fixes apply to new deployments. Where a finding touches that live
contract, the row says so.

**Two findings are about Judge's own trust model.** It helps to know it before reading those rows. Verdicts are
EIP-712 signatures by allowlisted judge keys, and anyone may relay them. The owner controls the signer set, so the
owner is already fully trusted for verdicts. The judge service signs only jobs that are in the Submitted state. It
takes the deliverable from the provider's own `JobSubmitted` log and relays the verdict itself at once, and the
signature leaves the service only inside that relay transaction.

**The ERC-8183 escrow is vendored, not ours.** It is `vendor/erc8183-escrow/AgenticCommerce.sol`, copied unchanged
from ArcBounty's repository at `ef5d100`; its sha256 still matches the copy-time hash in its README. It is the
escrow code Circle runs on Arc testnet and ArcBounty runs on Arc mainnet. Findings in that file are acknowledged
here, not patched: Judge does not fork the escrow it serves. They are raised with ArcBounty upstream (Sofiia7/ARC#54), and the
vendored copy's README now lists them for anyone who deploys that escrow.

Verdict labels follow the report: True positive, False positive, Design decision.

## Medium

**5.1.1 Signer revocation cannot undo write-once criteria** (`bnb/JudgeDeterministicPolicy`)

- Verdict: True positive. **Fixed** in `57e3e39`.
- `clearCriteria(jobId)` added, callable by the owner only.
- Before submission it works at any time. After submission it works only while the guardian has paused the policy
  (see 5.2.5).
- Tests: `test_5_1_1_*` in `OlympixScanBnb.t.sol`, including the report's own scenario: a rogue signer, then
  revocation, then clear, then the honest PASS settles.

**5.1.2 Provider inflates budget before fund; fund has no expected-amount check** (vendored escrow)

- Verdict: True positive, upstream. **Acknowledged.**
- The current ERC-8183 reference escrow, and the BNB kernel Judge supports, already take
  `fund(jobId, expectedBudget, ...)`.
- The vendored copy's README now tells deployers to approve exactly the agreed budget, and to prefer the current
  reference escrow where they can.
- Raised with ArcBounty upstream: Sofiia7/ARC#54.

**5.1.3 Signed verdicts not bound to latest revision or submission** (5 sites)

- Verdict: True positive. **Fixed** at sites a, c and d. **Mitigated** at sites b and e (see the table), in
  `57e3e39` and `44aceba`.
- The signed struct is unchanged, so the service, the web verifier and existing evidence files keep working.
- New function `supersede(jobId)`: a judge signer or the owner records a per-job floor. Any verdict or ruling
  signed at or before that moment is then refused, so the judge voids the old one before signing a corrected one.
  A relayer can no longer apply a superseded verdict.
- Limit: `supersede` is a call the judge makes. The judge service does not call it on its own yet when it re-judges
  a job, so until that is wired in, the operator calls `supersede` before a corrected verdict is signed. Site a
  (`VerdictBeforeSubmission`) needs no call.

| Site | Contract | Change | Tests |
|---|---|---|---|
| a | `JudgeEvaluatorBaseLayout` | Also refuses a verdict signed before the escrow's `submittedAt` (`VerdictBeforeSubmission`) | `test_olympix_5_1_3a_*` |
| b, e | `JudgeEvaluator` | `supersede`. Circle's Arc escrow stores no submission time or deliverable, so binding a verdict to the submission cannot be done on-chain here. It stays off-chain: the service rules above, and both verifiers (`verify.js` and the web verifier) check the verdict's deliverable against the provider's `JobSubmitted` log. **The live mainnet contract does not have `supersede`** | `test_olympix_5_1_3_*` |
| c | `JudgeArbitrator` | `supersede(jobId)` for rulings (`SupersededRuling`) | `test_olympix_5_1_3c_*` |
| d | `JudgeDeterministicPolicy` (BNB) | `supersede`. This policy already bound verdicts to the recorded deliverable and `submittedAt` | `test_5_1_3d_*` |

**5.1.4 Registration not enforced before fund** (`bnb/JudgeRouter`)

- Verdict: True positive. **Fixed** in `57e3e39`.
- `beforeAction` now reverts `PolicyNotSet` on `fund` for a job with no bound policy, so no money can enter a job
  that `settle` could never act on.
- Checked on the real BNB testnet kernel (fork suite).
- Tests: `test_5_1_4_*`.

## Low

**5.2.1 Selective feedback suppression via operator approval** (`JudgeReputationHookV2`)

- Verdict: True positive. **Fixed** in `44aceba`.
- A verdict the ERC-8004 registry refuses is now kept in `pendingFeedback`. Anyone can write it later with
  `retryFeedback(jobId)`, for example once the approval is gone. The tally's unrecorded count then drops.
- Tests: `test_olympix_5_2_1_*`, run against the real ERC-8004 registries, and a relay-gas sweep against a registry
  that burns its whole allowance. Every gas limit either settles the job with the verdict counted and queued, or
  settles nothing.

**5.2.2 Expiry boundary unenforced on submit/complete vs refund** (5 sites)

- Verdict: Design decision. **Acknowledged.**
- Sites a, b and e are in the vendored escrow and site c is the BNB kernel. ERC-8183 makes `claimRefund` at expiry
  the guaranteed exit, and an expired, unsettled job goes back to the client. Judge's conformance suite checks
  exactly that.
- Site d (`JudgeEvaluator`): the evaluator follows the escrow's state, and ERC-8183 leaves the final word on
  expiry to the escrow.
- Operational mitigation: the service settles each verdict as soon as it signs it, far ahead of `expiredAt`.

**5.2.3 Client-chosen evaluator can reject delivered work** (2 sites, vendored escrow)

- Verdict: Design decision (ERC-8183). **Acknowledged.**
- The client names the evaluator, and the provider has to check it before working. A neutral, deterministic
  evaluator whose verdicts anyone can recompute is the answer Judge offers to this problem.

**5.2.4 Settlement-time fee read, unbounded admin fee** (vendored escrow)

- Verdict: True positive, upstream. **Acknowledged.**
- Fees start at 0 in the kit's deployment. Snapshotting fees at `fund` is recommended upstream.

**5.2.5 Criteria clear bypasses write-once and pre-submission limits** (`JudgeEvaluatorBaseLayout`; the same function exists in `JudgeEvaluator`)

- Verdict: True positive. **Fixed** in `44aceba`.
- `clearCriteria` stays free before submission. After submission it now requires the guardian's pause
  (`PauseRequired`). This keeps the recovery for criteria a leaked key bound, but makes it an emergency step taken
  in the open, with no relay racing it.
- The owner already controls the signer set, so this adds no power the owner lacked.
- The live mainnet contract keeps the old rule.
- Tests: `test_olympix_5_2_5_*`, plus `test_owner_canClearPoisonedCriteria`, updated.

**5.2.6 Owner can time role handover; signer delay not tied to role possession** (`JudgeArbitrator`)

- Verdict: True positive. **Fixed** in `44aceba`.
- `acceptRole` is now callable by the principal (ArcBounty's Safe) only. ArcBounty therefore picks the moment the
  role lands, after reviewing the signers active then. `docs/ARBITRATOR.md` is updated.
- Test: `test_acceptRole_onlyPrincipal`.

## Mutation testing

The scan left 65 surviving mutants in Judge's own contracts (`src/`). We re-applied each one to the current source
and ran the full suite: 64 are now killed. 63 are killed by the 55 new tests in `MutationKills.t.sol`, and one more is
also killed by the 5.2.5 fix tests. One is equivalent: in `JudgeReputationHookV2.tally()`, `Tally memory` to
`Tally storage` returns the same values and only costs different gas. None survived because the behaviour was
wrong; the gaps were missing tests.

The new tests cover:

- every admin and lifecycle event, checked with all topics, data and emitter;
- each owner, guardian and pause modifier, with its exact error;
- the zero-address, signer and threshold checks;
- the reentrancy guards on every settling entry point, using a counterparty that calls back into a second job;
- the reputation hook's gas floors, checked against the EIP-150 63/64 rule.

Two limits, stated plainly:

- **Reentrancy guards.** Only the `JudgeEvaluator` case is reachable by a real client: it uses a hook attached
  to the job. For the base-layout evaluator, the arbitrator and the router, the guards are defence in depth
  against counterparties that are trusted and cannot call back today, so those tests use stand-in contracts.
- **Gas floors.** Two `ATTRIBUTE_GAS` mutants lower the floor by under 3,200 gas. The test catches the constant
  drifting from its formula; it does not show that the hook fails at the lower floor.

By our count, Judge's own contracts go from 221 of 286 mutants killed (77%) to 285 of 286. Across all 376
mutants, including the vendored escrow, that is 322 (86%).

The 53 survivors in `vendor/erc8183-escrow/AgenticCommerce.sol` are in the vendored escrow and are out of scope
for Judge's own suite.

## Summary

| | Count |
|---|---|
| Findings | 19 (10 issues) |
| Fixed in code | 8 findings (5.1.1, 5.1.3 a, c, d, 5.1.4, 5.2.1, 5.2.5, 5.2.6) |
| Mitigated: revocation added, submission binding stays off-chain on Arc | 2 findings (5.1.3 b, e) |
| Acknowledged: vendored escrow, BNB kernel or ERC-8183 design | 9 findings (5.1.2, 5.2.2 a to e, 5.2.3 a and b, 5.2.4) |
| False positives | 0 |

Thank you to Olympix and Arc for the scan. Questions are welcome in the group, or as an issue on the repository.
