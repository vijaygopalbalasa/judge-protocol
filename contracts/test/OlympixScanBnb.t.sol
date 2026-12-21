// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import "../src/bnb/JudgeDeterministicPolicy.sol";
import "../src/bnb/JudgeRouter.sol";
import "../src/mocks/MockBnbCommerce.sol";
import "../src/mocks/MockUSDC.sol";

/// @notice Regression tests for the Olympix BugPoCer scan of f0d67bc, BNB side: 5.1.1 (criteria a revoked signer
///         wrote could not be cleared), 5.1.3d (a superseded verdict stayed settleable) and 5.1.4 (a job could be
///         funded without a policy, leaving the provider's work unsettleable).
contract OlympixScanBnbTest is Test {
    MockUSDC usdc;
    MockBnbCommerce commerce;
    JudgeRouter router;
    JudgeDeterministicPolicy policy;

    address guardian = makeAddr("guardian");
    uint256 signerKey = 0xA11CE;
    address signer = vm.addr(signerKey);
    uint256 rogueKey = 0xBAD;
    address rogue = vm.addr(rogueKey);
    address client = makeAddr("client");
    address provider = makeAddr("provider");
    address relayer = makeAddr("relayer");
    address stranger = makeAddr("stranger");

    uint256 constant BUDGET = 5_000_000;
    bytes32 constant CRITERIA = keccak256("criteria-json-v1");
    bytes32 constant WRONG_CRITERIA = keccak256("criteria nobody agreed to");
    bytes32 constant DELIVERABLE = keccak256("manifest-canonical-json");
    bytes32 constant EVIDENCE = keccak256("verdict-core-json");

    function setUp() public {
        vm.warp(1_700_000_000);
        usdc = new MockUSDC();
        commerce = new MockBnbCommerce(address(usdc));
        router = new JudgeRouter(address(commerce));
        address[] memory signers = new address[](2);
        signers[0] = signer;
        signers[1] = rogue;
        policy = new JudgeDeterministicPolicy(address(router), address(commerce), guardian, signers);
        router.setPolicyWhitelist(address(policy), true);
        usdc.mint(client, 100e6);
        vm.prank(client);
        usdc.approve(address(commerce), type(uint256).max);
    }

    function _openJob(bool register) internal returns (uint256 jobId) {
        vm.prank(client);
        jobId = commerce.createJob(provider, address(router), block.timestamp + 2 days, "job", address(router));
        if (register) {
            vm.prank(client);
            router.registerJob(jobId, address(policy));
        }
        vm.prank(provider);
        commerce.setBudget(jobId, BUDGET, "");
    }

    function _fundAndSubmit(uint256 jobId) internal {
        vm.prank(client);
        commerce.fund(jobId, BUDGET, "");
        vm.prank(provider);
        commerce.submit(jobId, DELIVERABLE, "");
    }

    function _verdict(uint256 jobId, bool pass) internal view returns (JudgeDeterministicPolicy.Verdict memory v) {
        v = JudgeDeterministicPolicy.Verdict({
            jobId: jobId, criteriaHash: CRITERIA, deliverable: DELIVERABLE, score: pass ? 100 : 40, threshold: 100,
            pass: pass, evidenceHash: EVIDENCE, timestamp: uint64(block.timestamp)
        });
    }

    function _evidence(JudgeDeterministicPolicy.Verdict memory v, uint256 key) internal view returns (bytes memory) {
        (uint8 vv, bytes32 r, bytes32 s) = vm.sign(key, policy.verdictDigest(v));
        return abi.encode(v, abi.encodePacked(r, s, vv));
    }

    // ── 5.1.1: the owner can clear criteria a revoked signer wrote, but only before submission ──────────────

    function test_5_1_1_ownerClearsPoisonedCriteria_thenTheHonestVerdictSettles() public {
        uint256 jobId = _openJob(true);
        vm.prank(rogue);
        policy.registerCriteria(jobId, WRONG_CRITERIA);
        policy.setSigner(rogue, false);

        policy.clearCriteria(jobId);
        assertEq(policy.jobCriteria(jobId), bytes32(0));
        vm.prank(signer);
        policy.registerCriteria(jobId, CRITERIA);

        _fundAndSubmit(jobId);
        vm.prank(relayer);
        router.settle(jobId, _evidence(_verdict(jobId, true), signerKey));
        assertEq(usdc.balanceOf(provider), BUDGET, "provider paid against the real criteria");
    }

    function test_5_1_1_clearWorksWhileFunded() public {
        uint256 jobId = _openJob(true);
        vm.prank(rogue);
        policy.registerCriteria(jobId, WRONG_CRITERIA);
        vm.prank(client);
        commerce.fund(jobId, BUDGET, "");
        policy.clearCriteria(jobId);
        assertEq(policy.jobCriteria(jobId), bytes32(0));
    }

    function test_5_1_1_clearIsOwnerOnly() public {
        uint256 jobId = _openJob(true);
        vm.prank(rogue);
        policy.registerCriteria(jobId, WRONG_CRITERIA);
        vm.prank(signer);
        vm.expectRevert();
        policy.clearCriteria(jobId);
        vm.prank(stranger);
        vm.expectRevert();
        policy.clearCriteria(jobId);
    }

    function test_5_1_1_clearAfterSubmissionNeedsThePause() public {
        uint256 jobId = _openJob(true);
        vm.prank(rogue);
        policy.registerCriteria(jobId, WRONG_CRITERIA);
        _fundAndSubmit(jobId);
        vm.expectRevert(JudgeDeterministicPolicy.PauseRequired.selector);
        policy.clearCriteria(jobId);
        assertEq(policy.jobCriteria(jobId), WRONG_CRITERIA, "the criteria the provider delivered against stay bound");

        vm.prank(guardian);
        policy.setPaused(true);
        policy.clearCriteria(jobId);
        vm.prank(guardian);
        policy.setPaused(false);
        vm.prank(relayer);
        router.settle(jobId, _evidence(_verdict(jobId, true), signerKey));
        assertEq(usdc.balanceOf(provider), BUDGET, "after the open, paused recovery the honest verdict settles");
    }

    function test_5_1_1_clearWithNothingRegisteredReverts() public {
        uint256 jobId = _openJob(true);
        vm.expectRevert(JudgeDeterministicPolicy.NothingRegistered.selector);
        policy.clearCriteria(jobId);
    }

    function test_5_1_1_clearEmitsTheClearedHash() public {
        uint256 jobId = _openJob(true);
        vm.prank(rogue);
        policy.registerCriteria(jobId, WRONG_CRITERIA);
        vm.expectEmit(true, false, false, true, address(policy));
        emit JudgeDeterministicPolicy.CriteriaCleared(jobId, WRONG_CRITERIA);
        policy.clearCriteria(jobId);
    }

    // ── 5.1.3d: a signer or the owner can void earlier verdicts for a job ───────────────────────────────────

    function test_5_1_3d_supersededPassCannotSettle_newRejectDoes() public {
        uint256 jobId = _openJob(true);
        _fundAndSubmit(jobId);
        JudgeDeterministicPolicy.Verdict memory oldPass = _verdict(jobId, true);
        bytes memory oldEvidence = _evidence(oldPass, signerKey);

        vm.warp(block.timestamp + 10 minutes);
        vm.prank(signer);
        policy.supersede(jobId);
        vm.warp(block.timestamp + 1);
        bytes memory newEvidence = _evidence(_verdict(jobId, false), signerKey);

        (uint8 verdict,) = policy.check(jobId, oldEvidence);
        assertEq(verdict, policy.PENDING(), "the superseded PASS is void");
        vm.prank(provider);
        vm.expectRevert(JudgeRouter.NotDecided.selector);
        router.settle(jobId, oldEvidence);

        uint256 before = usdc.balanceOf(client);
        vm.prank(relayer);
        router.settle(jobId, newEvidence);
        assertEq(usdc.balanceOf(client), before + BUDGET, "the judge's latest verdict decides");
    }

    function test_5_1_3d_aVerdictSignedInTheSupersedeSecondIsAlsoVoid() public {
        uint256 jobId = _openJob(true);
        _fundAndSubmit(jobId);
        bytes memory sameSecond = _evidence(_verdict(jobId, true), signerKey);
        vm.prank(signer);
        policy.supersede(jobId);
        (uint8 verdict,) = policy.check(jobId, sameSecond);
        assertEq(verdict, policy.PENDING());
    }

    function test_5_1_3d_ownerCanSupersede_strangerAndRevokedSignerCannot() public {
        uint256 jobId = _openJob(true);
        policy.supersede(jobId);
        assertEq(policy.verdictFloor(jobId), block.timestamp);
        vm.prank(stranger);
        vm.expectRevert(JudgeDeterministicPolicy.NotSigner.selector);
        policy.supersede(jobId);
        policy.setSigner(rogue, false);
        vm.prank(rogue);
        vm.expectRevert(JudgeDeterministicPolicy.NotSigner.selector);
        policy.supersede(jobId);
    }

    function test_5_1_3d_supersedeEmits() public {
        uint256 jobId = _openJob(true);
        vm.expectEmit(true, false, false, true, address(policy));
        emit JudgeDeterministicPolicy.VerdictsSuperseded(jobId, uint64(block.timestamp));
        vm.prank(signer);
        policy.supersede(jobId);
    }

    function test_5_1_3d_withoutSupersedeAFreshVerdictStillSettles() public {
        uint256 jobId = _openJob(true);
        _fundAndSubmit(jobId);
        vm.prank(relayer);
        router.settle(jobId, _evidence(_verdict(jobId, true), signerKey));
        assertEq(usdc.balanceOf(provider), BUDGET);
    }

    // ── 5.1.4: the router refuses to let a job be funded before a policy is bound ──────────────────────────

    function test_5_1_4_fundWithoutRegisteredPolicyReverts() public {
        uint256 jobId = _openJob(false);
        vm.prank(client);
        vm.expectRevert(JudgeRouter.PolicyNotSet.selector);
        commerce.fund(jobId, BUDGET, "");
        assertEq(uint8(commerce.getJob(jobId).status), uint8(IBnbCommerce.JobStatus.Open), "nothing escrowed");
        assertEq(usdc.balanceOf(address(commerce)), 0);
    }

    function test_5_1_4_fundAfterRegistrationWorks() public {
        uint256 jobId = _openJob(true);
        vm.prank(client);
        commerce.fund(jobId, BUDGET, "");
        assertEq(uint8(commerce.getJob(jobId).status), uint8(IBnbCommerce.JobStatus.Funded));
    }

    function test_5_1_4_otherActionsOnAnUnregisteredJobStillPass() public {
        // createJob and setBudget ran in _openJob(false) without a policy; the client can still register late.
        uint256 jobId = _openJob(false);
        vm.prank(client);
        router.registerJob(jobId, address(policy));
        vm.prank(client);
        commerce.fund(jobId, BUDGET, "");
        assertEq(uint8(commerce.getJob(jobId).status), uint8(IBnbCommerce.JobStatus.Funded));
    }

    function test_5_1_4_beforeActionStillRefusesNonKernelCallers() public {
        vm.prank(stranger);
        vm.expectRevert(JudgeRouter.NotCommerce.selector);
        router.beforeAction(1, IBnbCommerce.fund.selector, "");
    }
}
