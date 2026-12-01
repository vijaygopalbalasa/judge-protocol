// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import "../src/JudgeReputationHookV2.sol";
import "../src/bnb/JudgeDeterministicPolicy.sol";
import "../src/bnb/JudgeRouter.sol";
import {RevertingReputation, SwitchableIdentity} from "./helpers/HostileErc8004.sol";

/// @dev An ERC-8004 reputation registry that tries to call back into the hook while it is being written to.
contract ReenteringReputation {
    JudgeReputationHookV2 public hook;
    uint256 public calls;
    bool public afterActionOk;
    bytes public afterActionRet;
    bool public unlinkOk;
    bool public linkOk;

    function arm(JudgeReputationHookV2 h) external {
        hook = h;
    }

    function giveFeedback(
        uint256 agentId,
        int128,
        uint8,
        string calldata,
        string calldata,
        string calldata,
        string calldata,
        bytes32
    ) external {
        calls++;
        (afterActionOk, afterActionRet) =
            address(hook).call(abi.encodeCall(hook.afterAction, (1, IACP.complete.selector, "")));
        (unlinkOk,) = address(hook).call(abi.encodeCall(hook.unlinkAgent, ()));
        (linkOk,) = address(hook).call(abi.encodeCall(hook.linkAgent, (agentId)));
    }
}

/// @notice Olympix pre-audit review tests for JudgeReputationHookV2 and JudgeDeterministicPolicy.
///         Every test name carries the finding ID it covers (see OLYMPIX_SUBMISSION.md).
contract OlympixReviewHookPolicyTest is Test {
    uint256 constant AGENT = 7;
    bytes32 constant EVIDENCE = keccak256("verdict-json");
    bytes32 constant DELIVERABLE = keccak256("deliverable");

    address acpAddr;
    address judgeAddr;
    address provider = makeAddr("provider");
    address client = makeAddr("client");
    SwitchableIdentity identity;

    // policy side
    JudgeDeterministicPolicy policy;
    address router = makeAddr("router");
    address commerce = makeAddr("commerce");
    address guardian = makeAddr("guardian");
    uint256 signerKey = 0xA11CE;
    address signer = vm.addr(signerKey);

    function setUp() public {
        vm.warp(1_790_000_000);
        acpAddr = makeAddr("acp");
        judgeAddr = makeAddr("judge");
        vm.etch(acpAddr, hex"00");
        vm.etch(judgeAddr, hex"00");
        identity = new SwitchableIdentity();
        identity.setAnswer(abi.encode(provider)); // getAgentWallet(AGENT) == provider

        address[] memory signers = new address[](1);
        signers[0] = signer;
        policy = new JudgeDeterministicPolicy(router, commerce, guardian, signers);
    }

    /* --------------------------- hook helpers --------------------------- */

    function _hook(address reputation) internal returns (JudgeReputationHookV2) {
        return new JudgeReputationHookV2(acpAddr, judgeAddr, address(identity), reputation);
    }

    function _fundAndLink(JudgeReputationHookV2 h, uint256 jobId) internal {
        vm.prank(provider);
        h.linkAgent(AGENT);
        IACP.Job memory job = IACP.Job({
            id: jobId, client: client, provider: provider, evaluator: judgeAddr, description: "job",
            budget: 5e6, expiredAt: block.timestamp + 1 days, status: IACP.JobStatus.Funded, hook: address(h)
        });
        vm.mockCall(acpAddr, abi.encodeWithSignature("getJob(uint256)", jobId), abi.encode(job));
        vm.prank(acpAddr);
        h.afterAction(jobId, IACP.fund.selector, "");
    }

    function _settle(JudgeReputationHookV2 h, uint256 jobId, bool pass) internal {
        vm.prank(acpAddr);
        h.afterAction(
            jobId, pass ? IACP.complete.selector : IACP.reject.selector, abi.encode(judgeAddr, EVIDENCE, bytes(""))
        );
    }

    /* ------------------------- F-06 / F-10 (hook) ------------------------ */

    /// A registry that calls back into the hook during giveFeedback cannot count a verdict twice or touch links.
    function test_F06_aReenteringRegistryCannotDoubleCountOrCorruptTheTally() public {
        ReenteringReputation rep = new ReenteringReputation();
        JudgeReputationHookV2 h = _hook(address(rep));
        rep.arm(h);
        _fundAndLink(h, 1);
        _settle(h, 1, true);

        assertEq(rep.calls(), 1);
        assertFalse(rep.afterActionOk(), "only the escrow may call afterAction");
        assertEq(bytes4(rep.afterActionRet()), JudgeReputationHookV2.OnlyACP.selector);
        assertFalse(rep.unlinkOk(), "the registry has no link to remove");
        assertFalse(rep.linkOk(), "the registry controls no agent");
        (uint64 passes, uint64 rejects, uint64 unrecorded) = h.tally(AGENT);
        assertEq(passes, 1);
        assertEq(rejects, 0);
        assertEq(unrecorded, 0);

        _settle(h, 1, true); // the same job again: its attribution was cleared, so nothing counts
        (passes,,) = h.tally(AGENT);
        assertEq(passes, 1);
    }

    /// The only events are the ones the hook means to emit, after the registry answered.
    function test_F10_exactlyOneOutcomeEventIsEmittedPerVerdict() public {
        ReenteringReputation rep = new ReenteringReputation();
        JudgeReputationHookV2 good = _hook(address(rep));
        rep.arm(good);
        _fundAndLink(good, 1);
        vm.recordLogs();
        _settle(good, 1, true);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].topics[0], JudgeReputationHookV2.VerdictRecorded.selector);

        JudgeReputationHookV2 bad = _hook(address(new RevertingReputation()));
        _fundAndLink(bad, 2);
        vm.recordLogs();
        _settle(bad, 2, false);
        logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].topics[0], JudgeReputationHookV2.VerdictNotRecorded.selector);
        (, uint64 rejects, uint64 unrecorded) = bad.tally(AGENT);
        assertEq(rejects, 1, "counted even though the registry refused");
        assertEq(unrecorded, 1);
    }

    /* ------------------------------ F-19 ------------------------------- */

    /// The assembly staticcall reads one word, and a short, oversized, failing or honest answer each lands correctly.
    function test_F19_identityAnswersAreReadSafely() public {
        JudgeReputationHookV2 h = _hook(address(new RevertingReputation()));

        identity.setAnswer(hex"01"); // shorter than a word
        vm.prank(provider);
        vm.expectRevert(JudgeReputationHookV2.NotAgentController.selector);
        h.linkAgent(AGENT);

        identity.setAnswer(new bytes(10_000)); // oversized (and more than the call's gas allowance can return)
        uint256 before = gasleft();
        vm.prank(provider);
        vm.expectRevert(JudgeReputationHookV2.NotAgentController.selector);
        h.linkAgent(AGENT);
        assertLt(before - gasleft(), 400_000, "the registry cannot make the hook spend more than its allowance");

        identity.setReverts(true);
        vm.prank(provider);
        vm.expectRevert(JudgeReputationHookV2.NotAgentController.selector);
        h.linkAgent(AGENT);

        identity.setReverts(false);
        identity.setAnswer(abi.encode(provider));
        vm.prank(provider);
        h.linkAgent(AGENT);
        (bool linked, uint256 agentId) = h.linkedAgent(provider);
        assertTrue(linked);
        assertEq(agentId, AGENT);
    }

    /* -------------------------- policy helpers -------------------------- */

    function _verdict(uint256 jobId, uint64 ts) internal pure returns (JudgeDeterministicPolicy.Verdict memory) {
        return JudgeDeterministicPolicy.Verdict({
            jobId: jobId, criteriaHash: keccak256("criteria"), deliverable: DELIVERABLE, score: 100, threshold: 100,
            pass: true, evidenceHash: EVIDENCE, timestamp: ts
        });
    }

    function _evidence(JudgeDeterministicPolicy.Verdict memory v) internal view returns (bytes memory) {
        (uint8 vv, bytes32 r, bytes32 s) = vm.sign(signerKey, policy.verdictDigest(v));
        return abi.encode(v, abi.encodePacked(r, s, vv));
    }

    function _submit(uint256 jobId) internal {
        vm.prank(router);
        policy.onSubmitted(jobId, DELIVERABLE, "");
    }

    /* ------------------------------ F-08 ------------------------------- */

    /// tryRecover's third return value is ignored on purpose: a bad signature is PENDING, never a revert.
    function test_F08_everyBadSignatureIsPendingNotARevert() public {
        _submit(1);
        JudgeDeterministicPolicy.Verdict memory v = _verdict(1, uint64(block.timestamp));
        bytes[2] memory bad = [bytes(hex"1234"), new bytes(65)];
        for (uint256 i = 0; i < bad.length; i++) {
            (uint8 verdict, bytes32 reason) = policy.check(1, abi.encode(v, bad[i]));
            assertEq(verdict, policy.PENDING());
            assertEq(reason, bytes32(0));
        }
        (uint8 vv, bytes32 r, bytes32 s) = vm.sign(0xBAD, policy.verdictDigest(v)); // not a signer
        (uint8 verdict2,) = policy.check(1, abi.encode(v, abi.encodePacked(r, s, vv)));
        assertEq(verdict2, policy.PENDING());

        (uint8 ok, bytes32 reasonOk) = policy.check(1, _evidence(v));
        assertEq(ok, policy.APPROVE());
        assertEq(reasonOk, EVIDENCE);
    }

    /* ------------------------------ F-13 ------------------------------- */

    function test_F13_aVerdictCountsFromTheSubmissionAndForExactlyOneDay() public {
        uint64 t0 = uint64(block.timestamp);
        _submit(1);

        (uint8 d,) = policy.check(1, _evidence(_verdict(1, t0 - 1)));
        assertEq(d, policy.PENDING(), "judged before the submission existed");
        (d,) = policy.check(1, _evidence(_verdict(1, t0 + 1)));
        assertEq(d, policy.PENDING(), "from the future");
        (d,) = policy.check(1, _evidence(_verdict(1, t0)));
        assertEq(d, policy.APPROVE());

        vm.warp(t0 + 1 days);
        (d,) = policy.check(1, _evidence(_verdict(1, t0)));
        assertEq(d, policy.APPROVE(), "exactly one day old is still fresh");
        vm.warp(t0 + 1 days + 1);
        (d,) = policy.check(1, _evidence(_verdict(1, t0)));
        assertEq(d, policy.PENDING(), "one second older is stale");
    }

    /* ------------------------------ F-22 ------------------------------- */

    /// The policy now declares the router's IJudgePolicy interface; calls through the interface behave as before.
    function test_F22_policyImplementsTheRouterInterface() public {
        IJudgePolicy declared = policy; // compiles only because the policy inherits the interface
        assertEq(address(declared), address(policy));
        assertEq(IJudgePolicy.check.selector, policy.check.selector);
        assertEq(IJudgePolicy.onSubmitted.selector, policy.onSubmitted.selector);

        vm.prank(router);
        IJudgePolicy(address(policy)).onSubmitted(1, DELIVERABLE, "");
        (uint8 verdict, bytes32 reason) =
            IJudgePolicy(address(policy)).check(1, _evidence(_verdict(1, uint64(block.timestamp))));
        assertEq(verdict, policy.APPROVE());
        assertEq(reason, EVIDENCE);
    }
}
