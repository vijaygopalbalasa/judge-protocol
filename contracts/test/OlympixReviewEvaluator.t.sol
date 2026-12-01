// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "../src/JudgeEvaluator.sol";
import "../src/JudgeEvaluatorBaseLayout.sol";
import "../src/JudgeAttestor.sol";
import "../src/mocks/MockACP.sol";
import "../src/mocks/MockUSDC.sol";

/// @dev A registry that re-enters the attestor once, to show what the attestor lets through (F-11).
contract ReenteringRegistry {
    JudgeAttestor public attestor;
    bytes public sig;
    uint256 public calls;
    bool public innerOk;

    function arm(JudgeAttestor a, bytes calldata s) external {
        attestor = a;
        sig = s;
    }

    function attestOutcome(bytes32 p, bytes32 b, bytes32 d, uint8 v, bytes calldata o) external {
        calls++;
        if (calls == 1) {
            bytes memory s = sig;
            (innerOk,) = address(attestor).call(abi.encodeCall(JudgeAttestor.attest, (p, b, d, v, o, s)));
        }
    }
}

/// @notice Olympix pre-audit review tests for JudgeEvaluator, JudgeEvaluatorBaseLayout and JudgeAttestor.
///         Every test name carries the finding ID it covers (see OLYMPIX_SUBMISSION.md).
contract OlympixReviewEvaluatorTest is Test {
    MockUSDC usdc;
    MockACP acp;
    JudgeEvaluator judge;
    JudgeEvaluatorBaseLayout baseJudge;
    address baseAcp;

    address guardian = makeAddr("guardian");
    address client = makeAddr("client");
    address provider = makeAddr("provider");
    uint256 signerKey = 0xA11CE;
    address signer = vm.addr(signerKey);

    bytes32 constant CRITERIA = keccak256("criteria-json-v1");
    bytes32 constant DELIVERABLE = keccak256("deliverable-payload");
    bytes32 constant EVIDENCE = keccak256("verdict-json");
    bytes32 constant ATT_TYPEHASH = keccak256(
        "Attestation(bytes32 preregistrationId,bytes32 bundleDigest,bytes32 attestationDigest,uint8 verdict,bytes obligationOutcomes)"
    );
    bytes32 constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");

    function setUp() public {
        vm.warp(1_790_000_000);
        usdc = new MockUSDC();
        acp = new MockACP(address(usdc));
        address[] memory signers = new address[](1);
        signers[0] = signer;
        judge = new JudgeEvaluator(address(acp), guardian, signers);

        baseAcp = makeAddr("baseAcp");
        vm.etch(baseAcp, hex"00");
        baseJudge = new JudgeEvaluatorBaseLayout(baseAcp, guardian, signers);

        usdc.mint(client, 100e6);
        vm.prank(client);
        usdc.approve(address(acp), type(uint256).max);
    }

    /* ----------------------------- helpers ----------------------------- */

    function _funded() internal returns (uint256 jobId) {
        vm.prank(client);
        jobId = acp.createJob(provider, address(judge), block.timestamp + 3 days, "job", address(0));
        vm.prank(provider);
        acp.setBudget(jobId, 5e6, "");
        vm.prank(client);
        acp.fund(jobId, "");
    }

    function _submitted() internal returns (uint256 jobId) {
        jobId = _funded();
        vm.prank(provider);
        acp.submit(jobId, DELIVERABLE, "");
    }

    function _verdict(uint256 jobId, uint64 ts) internal pure returns (JudgeEvaluator.Verdict memory) {
        return JudgeEvaluator.Verdict({
            jobId: jobId, criteriaHash: CRITERIA, deliverable: DELIVERABLE, score: 100, threshold: 100,
            pass: true, evidenceHash: EVIDENCE, timestamp: ts
        });
    }

    function _sign(bytes32 domain, bytes32 typehash, uint256 jobId, uint64 ts) internal view returns (bytes memory) {
        bytes32 sh = keccak256(abi.encode(typehash, jobId, CRITERIA, DELIVERABLE, uint8(100), uint8(100), true, EVIDENCE, ts));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, keccak256(abi.encodePacked("\x19\x01", domain, sh)));
        return abi.encodePacked(r, s, v);
    }

    function _signEval(JudgeEvaluator.Verdict memory v) internal view returns (bytes memory) {
        return _sign(judge.DOMAIN_SEPARATOR(), judge.VERDICT_TYPEHASH(), v.jobId, v.timestamp);
    }

    function _mockBaseJob(uint256 jobId, uint8 status, address evaluator) internal {
        JudgeEvaluatorBaseLayout.BaseJob memory j;
        j.client = client;
        j.provider = provider;
        j.status = status;
        j.evaluator = evaluator;
        j.description = "job";
        vm.mockCall(baseAcp, abi.encodeWithSignature("getJob(uint256)", jobId), abi.encode(j));
        vm.mockCall(baseAcp, abi.encodeWithSelector(IACP.complete.selector), abi.encode());
        vm.mockCall(baseAcp, abi.encodeWithSelector(IACP.reject.selector), abi.encode());
    }

    function _domain(string memory name, address verifying) internal view returns (bytes32) {
        return keccak256(abi.encode(DOMAIN_TYPEHASH, keccak256(bytes(name)), keccak256(bytes("1")), block.chainid, verifying));
    }

    /* ------------------------------ F-01 ------------------------------- */

    /// A failed relay says only which rule failed (4-byte selector), not which job or which timestamps.
    function test_F01_evaluatorStaleVerdictRevertCarriesOnlyASelector() public {
        uint256 jobId = _submitted();
        JudgeEvaluator.Verdict memory v = _verdict(jobId, uint64(block.timestamp - 2 days));
        bytes memory data = abi.encodeCall(JudgeEvaluator.relay, (v, _signEval(v)));
        (bool ok, bytes memory ret) = address(judge).call(data);
        assertFalse(ok);
        assertEq(ret.length, 4, "no context parameters");
        assertEq(bytes4(ret), JudgeEvaluator.StaleVerdict.selector);
    }

    function test_F01_evaluatorCriteriaMismatchRevertCarriesOnlyASelector() public {
        uint256 jobId = _funded();
        vm.prank(signer);
        judge.registerCriteria(jobId, keccak256("other"));
        vm.prank(provider);
        acp.submit(jobId, DELIVERABLE, "");
        JudgeEvaluator.Verdict memory v = _verdict(jobId, uint64(block.timestamp));
        (bool ok, bytes memory ret) = address(judge).call(abi.encodeCall(JudgeEvaluator.relay, (v, _signEval(v))));
        assertFalse(ok);
        assertEq(ret.length, 4);
        assertEq(bytes4(ret), JudgeEvaluator.CriteriaMismatch.selector);
    }

    /* ------------------------------ F-02 ------------------------------- */

    /// The guardian can pause, but cannot rotate signers: only the owner can (the NatSpec says otherwise).
    function test_F02_guardianCanPauseButCannotRotateSigners() public {
        address other = makeAddr("other");
        vm.startPrank(guardian);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, guardian));
        judge.setSigner(other, true);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, guardian));
        baseJudge.setSigner(other, true);
        judge.setPaused(true);
        baseJudge.setPaused(true);
        vm.stopPrank();
        assertTrue(judge.paused());
        assertTrue(baseJudge.paused());
        assertFalse(judge.isSigner(other));
        judge.setSigner(other, true); // the owner (this test) can
        assertTrue(judge.isSigner(other));
    }

    /* ------------------------------ F-03 ------------------------------- */

    /// Registering the zero hash used to emit an event and bind nothing; it now reverts with ZeroCriteria.
    /// (Before the fix this test failed with "next call did not revert as expected".)
    function test_F03_evaluatorRegisterCriteriaRevertsOnZero() public {
        uint256 jobId = _funded();
        vm.prank(signer);
        vm.expectRevert(JudgeEvaluator.ZeroCriteria.selector);
        judge.registerCriteria(jobId, bytes32(0));
        // the owner is held to the same rule
        vm.expectRevert(JudgeEvaluator.ZeroCriteria.selector);
        judge.registerCriteria(jobId, bytes32(0));
        assertEq(judge.jobCriteria(jobId), bytes32(0), "nothing bound");

        // a real hash still registers, once
        vm.prank(signer);
        judge.registerCriteria(jobId, CRITERIA);
        assertEq(judge.jobCriteria(jobId), CRITERIA);
        vm.prank(signer);
        vm.expectRevert(JudgeEvaluator.AlreadyRegistered.selector);
        judge.registerCriteria(jobId, CRITERIA);
    }

    function test_F03_baseLayoutRegisterCriteriaRevertsOnZero() public {
        _mockBaseJob(1, uint8(IACP.JobStatus.Funded), address(baseJudge));
        vm.prank(signer);
        vm.expectRevert(JudgeEvaluatorBaseLayout.ZeroCriteria.selector);
        baseJudge.registerCriteria(1, bytes32(0));
        assertEq(baseJudge.jobCriteria(1), bytes32(0));
        vm.prank(signer);
        baseJudge.registerCriteria(1, CRITERIA);
        assertEq(baseJudge.jobCriteria(1), CRITERIA);
    }

    /// A non-signer is still refused first, so the zero check leaks nothing to strangers.
    function test_F03_zeroCheckComesAfterTheCallerCheck() public {
        uint256 jobId = _funded();
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(JudgeEvaluator.NotSigner.selector);
        judge.registerCriteria(jobId, bytes32(0));
    }

    /* --------------------- F-15 / F-18: timestamp windows --------------------- */

    function test_F15_evaluatorAcceptsAVerdictExactlyOneDayOldAndNoOlder() public {
        uint256 stale = _submitted();
        uint256 edge = _submitted();
        uint256 future = _submitted();
        JudgeEvaluator.Verdict memory v = _verdict(stale, uint64(block.timestamp - 1 days - 1));
        bytes memory sig = _signEval(v);
        vm.expectRevert(JudgeEvaluator.StaleVerdict.selector);
        judge.relay(v, sig);

        v = _verdict(future, uint64(block.timestamp + 1));
        sig = _signEval(v);
        vm.expectRevert(JudgeEvaluator.StaleVerdict.selector);
        judge.relay(v, sig);

        v = _verdict(edge, uint64(block.timestamp - 1 days));
        judge.relay(v, _signEval(v));
        assertEq(uint8(acp.getJob(edge).status), uint8(IACP.JobStatus.Completed));
    }

    function test_F18_baseLayoutAcceptsAVerdictExactlyOneDayOldAndNoOlder() public {
        uint256 jobId = 7;
        _mockBaseJob(jobId, uint8(IACP.JobStatus.Submitted), address(baseJudge));
        bytes32 dom = baseJudge.DOMAIN_SEPARATOR();
        bytes32 th = baseJudge.VERDICT_TYPEHASH();

        uint64 ts = uint64(block.timestamp - 1 days - 1);
        JudgeEvaluatorBaseLayout.Verdict memory v = JudgeEvaluatorBaseLayout.Verdict(
            jobId, CRITERIA, DELIVERABLE, 100, 100, true, EVIDENCE, ts
        );
        bytes memory sig = _sign(dom, th, jobId, ts);
        vm.expectRevert(JudgeEvaluatorBaseLayout.StaleVerdict.selector);
        baseJudge.relay(v, sig);

        ts = uint64(block.timestamp + 1);
        v.timestamp = ts;
        sig = _sign(dom, th, jobId, ts);
        vm.expectRevert(JudgeEvaluatorBaseLayout.StaleVerdict.selector);
        baseJudge.relay(v, sig);

        ts = uint64(block.timestamp - 1 days);
        v.timestamp = ts;
        baseJudge.relay(v, _sign(dom, th, jobId, ts));
        assertEq(baseJudge.getVerdict(jobId).timestamp, ts);
        assertEq(baseJudge.completedCount(), 1);
    }

    /* ------------------------------ F-21 ------------------------------- */

    function test_F21_baseLayoutRefusesAJobItCannotRead() public {
        vm.mockCallRevert(baseAcp, abi.encodeWithSignature("getJob(uint256)", uint256(1)), "down");
        vm.prank(signer);
        vm.expectRevert(JudgeEvaluatorBaseLayout.UnreadableJob.selector);
        baseJudge.registerCriteria(1, CRITERIA);

        _mockBaseJob(2, 9, address(baseJudge)); // a status outside the enum
        vm.prank(signer);
        vm.expectRevert(JudgeEvaluatorBaseLayout.UnreadableJob.selector);
        baseJudge.registerCriteria(2, CRITERIA);

        vm.mockCall(baseAcp, abi.encodeWithSignature("getJob(uint256)", uint256(3)), hex"1234"); // not a Job at all
        vm.prank(signer);
        vm.expectRevert();
        baseJudge.registerCriteria(3, CRITERIA);
    }

    /* ----------- F-23..F-29: naming findings change no behaviour ---------- */

    function test_F23_setGuardianParameterNameDoesNotChangeTheSelector() public {
        assertEq(JudgeEvaluator.setGuardian.selector, bytes4(keccak256("setGuardian(address)")));
        address g = makeAddr("newGuardian");
        judge.setGuardian(g);
        assertEq(judge.guardian(), g);
    }

    function test_F24_baseLayoutDomainSeparatorMatchesEip712() public view {
        assertEq(baseJudge.DOMAIN_SEPARATOR(), _domain("JudgeEvaluator", address(baseJudge)));
    }

    function test_F25_evaluatorDomainSeparatorMatchesEip712() public view {
        assertEq(judge.DOMAIN_SEPARATOR(), _domain("JudgeEvaluator", address(judge)));
    }

    function test_F26_baseLayoutSetPausedParameterNameDoesNotChangeTheSelector() public {
        assertEq(JudgeEvaluatorBaseLayout.setPaused.selector, bytes4(keccak256("setPaused(bool)")));
        vm.prank(guardian);
        baseJudge.setPaused(true);
        assertTrue(baseJudge.paused());
    }

    function test_F27_evaluatorSetPausedParameterNameDoesNotChangeTheSelector() public {
        assertEq(JudgeEvaluator.setPaused.selector, bytes4(keccak256("setPaused(bool)")));
        vm.prank(guardian);
        judge.setPaused(true);
        assertTrue(judge.paused());
    }

    function test_F28_attestorDomainSeparatorMatchesEip712() public {
        JudgeAttestor att = new JudgeAttestor(address(judge), makeAddr("registry"));
        assertEq(att.DOMAIN_SEPARATOR(), _domain("JudgeAttestor", address(att)));
    }

    function test_F29_baseLayoutSetGuardianParameterNameDoesNotChangeTheSelector() public {
        assertEq(JudgeEvaluatorBaseLayout.setGuardian.selector, bytes4(keccak256("setGuardian(address)")));
        address g = makeAddr("newGuardian");
        baseJudge.setGuardian(g);
        assertEq(baseJudge.guardian(), g);
    }

    /* ------------------------------ F-11 ------------------------------- */

    /// The attestor keeps no state, so re-entry from the registry reaches only what the registry itself allows.
    function test_F11_attestorIsStatelessSoReentryReachesOnlyWhatTheRegistryAllows() public {
        ReenteringRegistry reg = new ReenteringRegistry();
        JudgeAttestor att = new JudgeAttestor(address(judge), address(reg));
        bytes32 id = keccak256("prereg");
        bytes32 bundle = keccak256("bundle");
        bytes32 attDigest = keccak256("attestation");
        bytes memory outcomes = hex"50";
        bytes32 sh = keccak256(abi.encode(ATT_TYPEHASH, id, bundle, attDigest, uint8(1), keccak256(outcomes)));
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(signerKey, keccak256(abi.encodePacked("\x19\x01", att.DOMAIN_SEPARATOR(), sh)));
        bytes memory sig = abi.encodePacked(r, s, v);
        reg.arm(att, sig);

        vm.recordLogs();
        att.attest(id, bundle, attDigest, 1, outcomes, sig);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(reg.calls(), 2, "the registry re-entered once");
        assertTrue(reg.innerOk(), "the attestor does not block it: replay protection is the registry's");
        assertEq(logs.length, 2);
        assertEq(logs[0].topics[0], JudgeAttestor.Attested.selector);
        assertEq(logs[1].topics[0], JudgeAttestor.Attested.selector);
        assertEq(address(uint160(uint256(logs[1].topics[2]))), signer);
    }
}
