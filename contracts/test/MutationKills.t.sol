// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import "@openzeppelin/contracts/utils/introspection/ERC165.sol";
import "../src/JudgeEvaluator.sol";
import "../src/JudgeEvaluatorBaseLayout.sol";
import "../src/JudgeArbitrator.sol";
import "../src/JudgeReputationHookV2.sol";
import "../src/bnb/JudgeRouter.sol";
import "../src/bnb/JudgeDeterministicPolicy.sol";
import "../src/interfaces/IBountyAdapter.sol";
import "../src/interfaces/IBnbCommerce.sol";
import "../src/mocks/MockACP.sol";
import "../src/mocks/MockBnbCommerce.sol";
import "../src/mocks/MockUSDC.sol";
import "./conformance/vendor/erc8183-base-contracts/ERC8183.sol";

/// Tests that pin behaviour a mutation run showed was unchecked: events, access modifiers, boundary flips, the
/// reentrancy guards and the hook's gas floors. One contract per source contract; each test names what it pins.

/*//////////////////////////////////////////////////////////////
                         HOSTILE COUNTERPARTIES
//////////////////////////////////////////////////////////////*/

/// @dev Calls back into a target once, from inside a counterparty's call, and keeps what happened.
abstract contract CallsBackOnce {
    address public reenterTarget;
    bytes public reenterData;
    bool public reentered;
    bool public reenterOk;
    bytes public reenterRet;

    function arm(address target, bytes calldata data) external {
        reenterTarget = target;
        reenterData = data;
    }

    function _callBack() internal {
        address target = reenterTarget;
        if (target == address(0)) return;
        reenterTarget = address(0);
        reentered = true;
        (reenterOk, reenterRet) = target.call(reenterData);
    }
}

/// @dev A job hook a client can attach on the ERC-8183 escrow: once armed, it calls back from afterAction.
contract ReenteringJobHook is CallsBackOnce, ERC165, IACPHook {
    function beforeAction(uint256, bytes4, bytes calldata) external {}

    function afterAction(uint256, bytes4, bytes calldata) external {
        _callBack();
    }

    function supportsInterface(bytes4 id) public view override(ERC165, IERC165) returns (bool) {
        return id == type(IACPHook).interfaceId || super.supportsInterface(id);
    }
}

/// @dev An escrow in the erc-8183/base-contracts Job layout that calls back from complete and reject.
contract BaseLayoutEscrowStub is CallsBackOnce {
    mapping(uint256 => JudgeEvaluatorBaseLayout.BaseJob) internal _jobs;

    function setJob(uint256 jobId, address evaluator, uint8 status, uint48 submittedAt) external {
        JudgeEvaluatorBaseLayout.BaseJob storage j = _jobs[jobId];
        j.client = address(0xC11E);
        j.provider = address(0xB0B);
        j.evaluator = evaluator;
        j.status = status;
        j.submittedAt = submittedAt;
        j.budget = 1;
        j.description = "job";
    }

    function getJob(uint256 jobId) external view returns (JudgeEvaluatorBaseLayout.BaseJob memory) {
        return _jobs[jobId];
    }

    function complete(uint256 jobId, bytes32, bytes calldata) external {
        _settle(jobId, uint8(IACP.JobStatus.Completed));
    }

    function reject(uint256 jobId, bytes32, bytes calldata) external {
        _settle(jobId, uint8(IACP.JobStatus.Rejected));
    }

    function _settle(uint256 jobId, uint8 to) internal {
        JudgeEvaluatorBaseLayout.BaseJob storage j = _jobs[jobId];
        require(msg.sender == j.evaluator && j.status == uint8(IACP.JobStatus.Submitted), "stub: cannot settle");
        j.status = to;
        _callBack();
    }
}

/// @dev An ArcBounty adapter that calls back from resolveDispute.
contract ReenteringBountyAdapter is CallsBackOnce, IBountyAdapter {
    uint256 public resolveCalls;
    string public sub = "ipfs://result";
    string public desc = "ipfs://description";

    function bounties(uint256 jobId) external view returns (BountyMeta memory m) {
        m.jobId = jobId;
        m.poster = address(0xB0B);
        m.inDispute = true;
        m.submittedResultHash = sub;
        m.ipfsDescHash = desc;
        m.tags = new string[](0);
    }

    function resolveDispute(uint256, bool, string calldata, uint8) external {
        resolveCalls++;
        _callBack();
    }

    function transferArbitrator(address) external {}
    function acceptArbitrator() external {}

    function arbitrator() external pure returns (address) {
        return address(0);
    }

    function pendingArbitrator() external pure returns (address) {
        return address(0);
    }
}

/// @dev A BNB kernel stand-in that calls back from complete.
contract ReenteringBnbCommerce is CallsBackOnce {
    mapping(uint256 => IBnbCommerce.Job) internal _jobs;

    function setJob(uint256 jobId, address client, address router, IBnbCommerce.JobStatus status) external {
        IBnbCommerce.Job storage j = _jobs[jobId];
        j.id = jobId;
        j.client = client;
        j.evaluator = router;
        j.hook = router;
        j.status = status;
    }

    function setStatus(uint256 jobId, IBnbCommerce.JobStatus status) external {
        _jobs[jobId].status = status;
    }

    function getJob(uint256 jobId) external view returns (IBnbCommerce.Job memory) {
        return _jobs[jobId];
    }

    function complete(uint256 jobId, bytes32, bytes calldata) external {
        require(_jobs[jobId].status == IBnbCommerce.JobStatus.Submitted, "stub: not submitted");
        _jobs[jobId].status = IBnbCommerce.JobStatus.Completed;
        _callBack();
    }

    function reject(uint256 jobId, bytes32, bytes calldata) external {
        require(_jobs[jobId].status == IBnbCommerce.JobStatus.Submitted, "stub: not submitted");
        _jobs[jobId].status = IBnbCommerce.JobStatus.Rejected;
        _callBack();
    }
}

/// @dev A router policy that approves every job.
contract ApproveEverythingPolicy is IJudgePolicy {
    function onSubmitted(uint256, bytes32, bytes calldata) external {}

    function check(uint256, bytes calldata) external pure returns (uint8, bytes32) {
        return (1, keccak256("approved"));
    }
}

/*//////////////////////////////////////////////////////////////
                            JudgeEvaluator
//////////////////////////////////////////////////////////////*/

contract JudgeEvaluatorMutationKillsTest is Test {
    MockUSDC usdc;
    MockACP acp;
    JudgeEvaluator judge;

    address guardian = makeAddr("guardian");
    uint256 signerKey = 0xA11CE;
    address signer = vm.addr(signerKey);
    address client = makeAddr("client");
    address provider = makeAddr("provider");
    address stranger = makeAddr("stranger");

    uint256 constant BUDGET = 5_000_000;
    bytes32 constant CRITERIA = keccak256("criteria-json-v1");
    bytes32 constant DELIVERABLE = keccak256("deliverable-payload");
    bytes32 constant EVIDENCE = keccak256("verdict-json");

    function setUp() public {
        usdc = new MockUSDC();
        acp = new MockACP(address(usdc));
        judge = new JudgeEvaluator(address(acp), guardian, _signers());
        usdc.mint(client, 100e6);
        vm.prank(client);
        usdc.approve(address(acp), type(uint256).max);
    }

    function _signers() internal view returns (address[] memory s) {
        s = new address[](1);
        s[0] = signer;
    }

    function _funded(address hook) internal returns (uint256 jobId) {
        vm.prank(client);
        jobId = acp.createJob(provider, address(judge), block.timestamp + 1 days, "job", hook);
        vm.prank(provider);
        acp.setBudget(jobId, BUDGET, "");
        vm.prank(client);
        acp.fund(jobId, "");
    }

    function _submitted(address hook) internal returns (uint256 jobId) {
        jobId = _funded(hook);
        vm.prank(provider);
        acp.submit(jobId, DELIVERABLE, "");
    }

    function _verdict(uint256 jobId, bool pass) internal view returns (JudgeEvaluator.Verdict memory) {
        return JudgeEvaluator.Verdict({
            jobId: jobId, criteriaHash: CRITERIA, deliverable: DELIVERABLE, score: pass ? 100 : 20, threshold: 100,
            pass: pass, evidenceHash: EVIDENCE, timestamp: uint64(block.timestamp)
        });
    }

    function _sign(JudgeEvaluator.Verdict memory v) internal view returns (bytes memory) {
        bytes32 structHash = keccak256(abi.encode(judge.VERDICT_TYPEHASH(), v.jobId, v.criteriaHash, v.deliverable,
            v.score, v.threshold, v.pass, v.evidenceHash, v.timestamp));
        (uint8 vv, bytes32 r, bytes32 s) =
            vm.sign(signerKey, keccak256(abi.encodePacked("\x19\x01", judge.DOMAIN_SEPARATOR(), structHash)));
        return abi.encodePacked(r, s, vv);
    }

    function test_constructor_refusesAZeroEscrowOrAZeroGuardianOnItsOwn() public {
        vm.expectRevert(JudgeEvaluator.ZeroAddress.selector);
        new JudgeEvaluator(address(0), guardian, _signers());
        vm.expectRevert(JudgeEvaluator.ZeroAddress.selector);
        new JudgeEvaluator(address(acp), address(0), _signers());
    }

    function test_constructor_announcesEachInitialSigner() public {
        address next = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectEmit(true, true, true, true, next);
        emit JudgeEvaluator.SignerUpdated(signer, true);
        new JudgeEvaluator(address(acp), guardian, _signers());
    }

    function test_registerCriteria_announcesTheHash() public {
        uint256 jobId = _funded(address(0));
        vm.expectEmit(true, true, true, true, address(judge));
        emit JudgeEvaluator.CriteriaRegistered(jobId, CRITERIA);
        vm.prank(signer);
        judge.registerCriteria(jobId, CRITERIA);
    }

    function test_relay_isRefusedWhilePaused() public {
        uint256 jobId = _submitted(address(0));
        JudgeEvaluator.Verdict memory v = _verdict(jobId, true);
        bytes memory sig = _sign(v);
        vm.prank(guardian);
        judge.setPaused(true);
        vm.prank(stranger);
        vm.expectRevert(JudgeEvaluator.Paused_.selector);
        judge.relay(v, sig);
    }

    function test_verdict_announcesItsFieldsAndSigner() public {
        uint256 jobId = _submitted(address(0));
        JudgeEvaluator.Verdict memory v = _verdict(jobId, false);
        bytes memory sig = _sign(v);
        vm.expectEmit(true, true, true, true, address(judge));
        emit JudgeEvaluator.VerdictSubmitted(jobId, false, 20, CRITERIA, DELIVERABLE, EVIDENCE, signer);
        vm.prank(stranger);
        judge.relay(v, sig);
    }

    /// A client's job hook runs inside the escrow's complete; from there it relays a verdict for another job.
    function _hookReentersWhileSettling(bool outerIsSubmitVerdict) internal {
        ReenteringJobHook hook = new ReenteringJobHook();
        uint256 outerJob = _submitted(address(hook));
        uint256 innerJob = _submitted(address(0));
        JudgeEvaluator.Verdict memory inner = _verdict(innerJob, true);
        hook.arm(address(judge), abi.encodeCall(JudgeEvaluator.relay, (inner, _sign(inner))));

        JudgeEvaluator.Verdict memory outer = _verdict(outerJob, true);
        bytes memory sig = _sign(outer);
        if (outerIsSubmitVerdict) {
            vm.prank(signer);
            judge.submitVerdict(outer, sig);
        } else {
            vm.prank(stranger);
            judge.relay(outer, sig);
        }

        assertTrue(hook.reentered(), "the hook ran inside the settlement");
        assertFalse(hook.reenterOk(), "a nested relay is refused");
        assertEq(bytes4(hook.reenterRet()), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(uint256(acp.getJob(outerJob).status), uint256(IACP.JobStatus.Completed));
        assertEq(uint256(acp.getJob(innerJob).status), uint256(IACP.JobStatus.Submitted), "inner job untouched");
        assertEq(judge.verdictCount(), 1);
    }

    function test_relay_cannotBeReenteredFromAJobHookDuringARelay() public {
        _hookReentersWhileSettling(false);
    }

    function test_relay_cannotBeReenteredFromAJobHookDuringSubmitVerdict() public {
        _hookReentersWhileSettling(true);
    }

    function test_setSigner_announcesTheChange() public {
        address next = makeAddr("nextSigner");
        vm.expectEmit(true, true, true, true, address(judge));
        emit JudgeEvaluator.SignerUpdated(next, true);
        judge.setSigner(next, true);
    }

    function test_setPaused_announcesTheState() public {
        vm.expectEmit(true, true, true, true, address(judge));
        emit JudgeEvaluator.Paused(true);
        vm.prank(guardian);
        judge.setPaused(true);
    }

    function test_setGuardian_onlyTheOwner() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        judge.setGuardian(stranger);
        assertEq(judge.guardian(), guardian);
    }

    function test_setGuardian_announcesTheNewGuardian() public {
        address next = makeAddr("nextGuardian");
        vm.expectEmit(true, true, true, true, address(judge));
        emit JudgeEvaluator.GuardianUpdated(next);
        judge.setGuardian(next);
        assertEq(judge.guardian(), next);
    }

    function test_withdraw_announcesTheTransfer() public {
        usdc.mint(address(judge), 7);
        address to = makeAddr("treasury");
        vm.expectEmit(true, true, true, true, address(judge));
        emit JudgeEvaluator.Withdrawn(address(usdc), to, 7);
        judge.withdraw(address(usdc), to, 7);
        assertEq(usdc.balanceOf(to), 7);
    }
}

/*//////////////////////////////////////////////////////////////
                       JudgeEvaluatorBaseLayout
//////////////////////////////////////////////////////////////*/

contract JudgeEvaluatorBaseLayoutMutationKillsTest is Test {
    MockUSDC usdc;
    ERC8183 escrow;
    JudgeEvaluatorBaseLayout judge;

    address admin = makeAddr("admin");
    address guardian = makeAddr("guardian");
    uint256 signerKey = 0xA11CE;
    address signer = vm.addr(signerKey);
    address client = makeAddr("client");
    address provider = makeAddr("provider");
    address stranger = makeAddr("stranger");

    uint256 constant BUDGET = 5_000_000;
    bytes32 constant CRITERIA = keccak256("criteria-json-v1");
    bytes32 constant DELIVERABLE = keccak256("deliverable-payload");
    bytes32 constant EVIDENCE = keccak256("verdict-json");

    function setUp() public {
        usdc = new MockUSDC();
        ERC8183 impl = new ERC8183();
        escrow = ERC8183(
            address(
                new ERC1967Proxy(
                    address(impl), abi.encodeCall(ERC8183.initialize, (makeAddr("treasury"), admin))
                )
            )
        );
        vm.prank(admin);
        escrow.setPaymentTokenAllowed(address(usdc), true);
        judge = new JudgeEvaluatorBaseLayout(address(escrow), guardian, _signers());
        usdc.mint(client, 100e6);
        vm.prank(client);
        usdc.approve(address(escrow), type(uint256).max);
    }

    function _signers() internal view returns (address[] memory s) {
        s = new address[](1);
        s[0] = signer;
    }

    function _funded() internal returns (uint256 jobId) {
        vm.prank(client);
        jobId = escrow.createJob(provider, address(judge), uint48(block.timestamp + 1 days), "job", address(0), 0);
        vm.prank(provider);
        escrow.setBudget(jobId, address(usdc), BUDGET, "");
        vm.prank(client);
        escrow.fund(jobId, address(usdc), BUDGET, "");
    }

    function _submitted() internal returns (uint256 jobId) {
        jobId = _funded();
        vm.prank(provider);
        escrow.submit(jobId, DELIVERABLE, "");
    }

    function _verdict(uint256 jobId, bool pass) internal view returns (JudgeEvaluatorBaseLayout.Verdict memory) {
        return _scored(jobId, pass, pass ? 100 : 20, 100);
    }

    function _scored(uint256 jobId, bool pass, uint8 score, uint8 threshold)
        internal
        view
        returns (JudgeEvaluatorBaseLayout.Verdict memory)
    {
        return JudgeEvaluatorBaseLayout.Verdict({
            jobId: jobId, criteriaHash: CRITERIA, deliverable: DELIVERABLE, score: score, threshold: threshold,
            pass: pass, evidenceHash: EVIDENCE, timestamp: uint64(block.timestamp)
        });
    }

    function _sign(JudgeEvaluatorBaseLayout j, JudgeEvaluatorBaseLayout.Verdict memory v)
        internal
        view
        returns (bytes memory)
    {
        bytes32 structHash = keccak256(abi.encode(j.VERDICT_TYPEHASH(), v.jobId, v.criteriaHash, v.deliverable,
            v.score, v.threshold, v.pass, v.evidenceHash, v.timestamp));
        (uint8 vv, bytes32 r, bytes32 s) =
            vm.sign(signerKey, keccak256(abi.encodePacked("\x19\x01", j.DOMAIN_SEPARATOR(), structHash)));
        return abi.encodePacked(r, s, vv);
    }

    function _status(uint256 jobId) internal view returns (uint8) {
        return uint8(escrow.getJob(jobId).status);
    }

    function _pause() internal {
        vm.prank(guardian);
        judge.setPaused(true);
    }

    // ── construction ─────────────────────────────────────────────────────────

    function test_constructor_refusesAZeroEscrowOrAZeroGuardianOnItsOwn() public {
        vm.expectRevert(JudgeEvaluatorBaseLayout.ZeroAddress.selector);
        new JudgeEvaluatorBaseLayout(address(0), guardian, _signers());
        vm.expectRevert(JudgeEvaluatorBaseLayout.ZeroAddress.selector);
        new JudgeEvaluatorBaseLayout(address(escrow), address(0), _signers());
    }

    function test_constructor_announcesEachInitialSigner() public {
        address next = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectEmit(true, true, true, true, next);
        emit JudgeEvaluatorBaseLayout.SignerUpdated(signer, true);
        new JudgeEvaluatorBaseLayout(address(escrow), guardian, _signers());
    }

    // ── criteria ─────────────────────────────────────────────────────────────

    function test_registerCriteria_isRefusedWhilePaused() public {
        uint256 jobId = _funded();
        _pause();
        vm.prank(signer);
        vm.expectRevert(JudgeEvaluatorBaseLayout.Paused_.selector);
        judge.registerCriteria(jobId, CRITERIA);
    }

    function test_registerCriteria_theOwnerMayAndAStrangerMayNot() public {
        uint256 jobId = _funded();
        vm.prank(stranger);
        vm.expectRevert(JudgeEvaluatorBaseLayout.NotSigner.selector);
        judge.registerCriteria(jobId, CRITERIA);

        assertFalse(judge.isSigner(address(this)), "the owner is not a signer here");
        judge.registerCriteria(jobId, CRITERIA);
        assertEq(judge.jobCriteria(jobId), CRITERIA);
    }

    function test_registerCriteria_announcesTheHash() public {
        uint256 jobId = _funded();
        vm.expectEmit(true, true, true, true, address(judge));
        emit JudgeEvaluatorBaseLayout.CriteriaRegistered(jobId, CRITERIA);
        vm.prank(signer);
        judge.registerCriteria(jobId, CRITERIA);
    }

    function test_clearCriteria_onlyTheOwner() public {
        uint256 jobId = _funded();
        vm.prank(signer);
        judge.registerCriteria(jobId, CRITERIA);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        judge.clearCriteria(jobId);
        assertEq(judge.jobCriteria(jobId), CRITERIA);
    }

    function test_clearCriteria_needsSomethingRegistered_andClearsWhatIs() public {
        uint256 jobId = _funded();
        vm.expectRevert(JudgeEvaluatorBaseLayout.NothingRegistered.selector);
        judge.clearCriteria(jobId);

        vm.prank(signer);
        judge.registerCriteria(jobId, CRITERIA);
        vm.expectEmit(true, true, true, true, address(judge));
        emit JudgeEvaluatorBaseLayout.CriteriaCleared(jobId, CRITERIA);
        judge.clearCriteria(jobId);
        assertEq(judge.jobCriteria(jobId), bytes32(0));
    }

    // ── verdicts ─────────────────────────────────────────────────────────────

    function test_submitVerdict_isRefusedWhilePaused() public {
        uint256 jobId = _submitted();
        JudgeEvaluatorBaseLayout.Verdict memory v = _verdict(jobId, true);
        bytes memory sig = _sign(judge, v);
        _pause();
        vm.prank(signer);
        vm.expectRevert(JudgeEvaluatorBaseLayout.Paused_.selector);
        judge.submitVerdict(v, sig);
    }

    function test_relay_isRefusedWhilePaused() public {
        uint256 jobId = _submitted();
        JudgeEvaluatorBaseLayout.Verdict memory v = _verdict(jobId, true);
        bytes memory sig = _sign(judge, v);
        _pause();
        vm.prank(stranger);
        vm.expectRevert(JudgeEvaluatorBaseLayout.Paused_.selector);
        judge.relay(v, sig);
    }

    function test_submitVerdict_theOwnerMayAndAStrangerMayNot() public {
        uint256 jobId = _submitted();
        JudgeEvaluatorBaseLayout.Verdict memory v = _verdict(jobId, true);
        bytes memory sig = _sign(judge, v);
        vm.prank(stranger);
        vm.expectRevert(JudgeEvaluatorBaseLayout.NotSigner.selector);
        judge.submitVerdict(v, sig);

        judge.submitVerdict(v, sig);
        assertEq(_status(jobId), uint8(IACP.JobStatus.Completed));
    }

    function test_aPassBelowItsOwnThresholdIsRefused_aboveItCompletes() public {
        uint256 low = _submitted();
        JudgeEvaluatorBaseLayout.Verdict memory v = _scored(low, true, 50, 60);
        bytes memory sig = _sign(judge, v);
        vm.expectRevert(JudgeEvaluatorBaseLayout.ScoreBelowThreshold.selector);
        judge.relay(v, sig);

        uint256 high = _submitted();
        v = _scored(high, true, 100, 60);
        judge.relay(v, _sign(judge, v));
        assertEq(_status(high), uint8(IACP.JobStatus.Completed));
    }

    function test_verdict_announcesItsFieldsAndSigner() public {
        uint256 jobId = _submitted();
        JudgeEvaluatorBaseLayout.Verdict memory v = _verdict(jobId, false);
        bytes memory sig = _sign(judge, v);
        vm.expectEmit(true, true, true, true, address(judge));
        emit JudgeEvaluatorBaseLayout.VerdictSubmitted(jobId, false, 20, CRITERIA, DELIVERABLE, EVIDENCE, signer);
        judge.relay(v, sig);
    }

    /// The escrow calls back while the judge is settling one job, relaying a verdict for another job.
    function _escrowReentersWhileSettling(bool outerIsSubmitVerdict) internal {
        BaseLayoutEscrowStub stub = new BaseLayoutEscrowStub();
        JudgeEvaluatorBaseLayout j = new JudgeEvaluatorBaseLayout(address(stub), guardian, _signers());
        stub.setJob(1, address(j), uint8(IACP.JobStatus.Submitted), uint48(block.timestamp));
        stub.setJob(2, address(j), uint8(IACP.JobStatus.Submitted), uint48(block.timestamp));
        JudgeEvaluatorBaseLayout.Verdict memory inner = _verdict(2, true);
        stub.arm(address(j), abi.encodeCall(JudgeEvaluatorBaseLayout.relay, (inner, _sign(j, inner))));

        JudgeEvaluatorBaseLayout.Verdict memory outer = _verdict(1, true);
        bytes memory sig = _sign(j, outer);
        if (outerIsSubmitVerdict) {
            vm.prank(signer);
            j.submitVerdict(outer, sig);
        } else {
            vm.prank(stranger);
            j.relay(outer, sig);
        }

        assertTrue(stub.reentered(), "the escrow called back inside the settlement");
        assertFalse(stub.reenterOk(), "a nested relay is refused");
        assertEq(bytes4(stub.reenterRet()), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(stub.getJob(2).status, uint8(IACP.JobStatus.Submitted), "inner job untouched");
        assertEq(j.verdictCount(), 1);
    }

    function test_relay_cannotBeReenteredDuringARelay() public {
        _escrowReentersWhileSettling(false);
    }

    function test_relay_cannotBeReenteredDuringSubmitVerdict() public {
        _escrowReentersWhileSettling(true);
    }

    // ── admin ────────────────────────────────────────────────────────────────

    function test_setSigner_refusesZero_andAddsARealSigner() public {
        vm.expectRevert(JudgeEvaluatorBaseLayout.ZeroAddress.selector);
        judge.setSigner(address(0), true);

        address next = makeAddr("nextSigner");
        vm.expectEmit(true, true, true, true, address(judge));
        emit JudgeEvaluatorBaseLayout.SignerUpdated(next, true);
        judge.setSigner(next, true);
        assertTrue(judge.isSigner(next));
    }

    function test_setPaused_onlyTheGuardian() public {
        vm.prank(stranger);
        vm.expectRevert(JudgeEvaluatorBaseLayout.NotGuardian.selector);
        judge.setPaused(true);
        assertFalse(judge.paused());
    }

    function test_setPaused_announcesTheState() public {
        vm.expectEmit(true, true, true, true, address(judge));
        emit JudgeEvaluatorBaseLayout.Paused(true);
        _pause();
        assertTrue(judge.paused());
    }

    function test_setGuardian_onlyTheOwner() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        judge.setGuardian(stranger);
        assertEq(judge.guardian(), guardian);
    }

    function test_setGuardian_announcesTheNewGuardian() public {
        address next = makeAddr("nextGuardian");
        vm.expectEmit(true, true, true, true, address(judge));
        emit JudgeEvaluatorBaseLayout.GuardianUpdated(next);
        judge.setGuardian(next);
        assertEq(judge.guardian(), next);
    }

    function test_withdraw_onlyTheOwner() public {
        usdc.mint(address(judge), 7);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        judge.withdraw(address(usdc), stranger, 7);
        assertEq(usdc.balanceOf(address(judge)), 7);
    }

    function test_withdraw_refusesTheZeroAddress_andPaysARealOne() public {
        usdc.mint(address(judge), 7);
        vm.expectRevert(JudgeEvaluatorBaseLayout.ZeroAddress.selector);
        judge.withdraw(address(usdc), address(0), 7);

        address to = makeAddr("treasury");
        vm.expectEmit(true, true, true, true, address(judge));
        emit JudgeEvaluatorBaseLayout.Withdrawn(address(usdc), to, 7);
        judge.withdraw(address(usdc), to, 7);
        assertEq(usdc.balanceOf(to), 7);
    }
}

/*//////////////////////////////////////////////////////////////
                         JudgeReputationHookV2
//////////////////////////////////////////////////////////////*/

contract JudgeReputationHookV2MutationKillsTest is Test {
    JudgeReputationHookV2 hook;

    function setUp() public {
        // The constructor only needs addresses with code; the floors are constants.
        hook = new JudgeReputationHookV2(address(this), address(this), address(this), address(this));
    }

    /// A call forwards at most the gas in hand less a 64th of it (EIP-150). Each floor, less the 40,000 the formula
    /// keeps for the hook's own work, must still forward the registry calls their full allowance after that cut.
    function test_gasFloors_coverEachRegistryAllowanceAfterTheEip150Cut() public view {
        uint256 margin = 40_000;
        assertGe(_forwarded(hook.ATTRIBUTE_GAS() - margin), 2 * hook.IDENTITY_GAS(), "two identity reads, full allowance");
        assertGe(_forwarded(hook.RECORD_GAS() - margin), hook.FEEDBACK_GAS(), "giveFeedback, full allowance");
    }

    function _forwarded(uint256 available) internal pure returns (uint256) {
        return available - available / 64;
    }
}

/*//////////////////////////////////////////////////////////////
                            JudgeArbitrator
//////////////////////////////////////////////////////////////*/

contract JudgeArbitratorMutationKillsTest is Test {
    ReenteringBountyAdapter adapter;
    JudgeArbitrator arb;

    address principal = makeAddr("principal");
    address stranger = makeAddr("stranger");
    uint256 signerKey = 0xA11CE;
    address signer = vm.addr(signerKey);

    string constant CID = "ipfs://ruling";

    function setUp() public {
        vm.warp(1_780_000_000);
        adapter = new ReenteringBountyAdapter();
        arb = new JudgeArbitrator(address(adapter), principal, _signers());
    }

    function _signers() internal view returns (address[] memory s) {
        s = new address[](1);
        s[0] = signer;
    }

    function _ruling(uint256 jobId) internal view returns (JudgeArbitrator.Ruling memory) {
        return JudgeArbitrator.Ruling({
            jobId: jobId, submissionHash: keccak256(bytes(adapter.sub())),
            descriptionHash: keccak256(bytes(adapter.desc())), payProvider: true, rulingCid: CID,
            reputationPenalty: 0, issuedAt: uint64(block.timestamp)
        });
    }

    function _sig(JudgeArbitrator.Ruling memory r) internal view returns (bytes memory) {
        (uint8 v, bytes32 rr, bytes32 s) = vm.sign(signerKey, arb.rulingDigest(r));
        return abi.encodePacked(rr, s, v);
    }

    function test_constructor_announcesEachInitialSigner() public {
        address next = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectEmit(true, true, true, true, next);
        emit JudgeArbitrator.SignerAdded(signer, block.timestamp);
        new JudgeArbitrator(address(adapter), principal, _signers());
    }

    /// The adapter calls back while a dispute is being settled, relaying a signed ruling for another dispute.
    function _adapterReentersWhileSettling(bool outerIsPrincipal) internal {
        JudgeArbitrator.Ruling memory inner = _ruling(2);
        adapter.arm(address(arb), abi.encodeCall(JudgeArbitrator.resolve, (inner, _sig(inner))));

        if (outerIsPrincipal) {
            vm.prank(principal);
            arb.resolveAsPrincipal(1, true, CID, 0);
        } else {
            JudgeArbitrator.Ruling memory outer = _ruling(1);
            bytes memory sig = _sig(outer);
            vm.prank(stranger);
            arb.resolve(outer, sig);
        }

        assertTrue(adapter.reentered(), "the adapter called back inside the settlement");
        assertFalse(adapter.reenterOk(), "a nested ruling is refused");
        assertEq(bytes4(adapter.reenterRet()), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(adapter.resolveCalls(), 1, "only the outer dispute was settled");
    }

    function test_resolve_cannotBeReenteredDuringASignedRuling() public {
        _adapterReentersWhileSettling(false);
    }

    function test_resolve_cannotBeReenteredDuringAPrincipalRuling() public {
        _adapterReentersWhileSettling(true);
    }

    function test_addSigner_announcesWhenItBecomesActive() public {
        address next = makeAddr("nextSigner");
        vm.expectEmit(true, true, true, true, address(arb));
        emit JudgeArbitrator.SignerAdded(next, block.timestamp + arb.SIGNER_DELAY());
        arb.addSigner(next);
    }

    function test_removeSigner_onlyTheOwner() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        arb.removeSigner(signer);
        assertTrue(arb.isActiveSigner(signer));
    }

    function test_removeSigner_announcesTheRemoval() public {
        vm.expectEmit(true, true, true, true, address(arb));
        emit JudgeArbitrator.SignerRemoved(signer);
        arb.removeSigner(signer);
        assertFalse(arb.isActiveSigner(signer));
    }

    function test_setPaused_announcesTheState() public {
        vm.expectEmit(true, true, true, true, address(arb));
        emit JudgeArbitrator.PausedSet(true);
        arb.setPaused(true);
    }
}

/*//////////////////////////////////////////////////////////////
                              JudgeRouter
//////////////////////////////////////////////////////////////*/

contract JudgeRouterMutationKillsTest is Test {
    MockUSDC usdc;
    MockBnbCommerce commerce;
    JudgeRouter router;
    ApproveEverythingPolicy policy;

    address client = makeAddr("client");
    address provider = makeAddr("provider");
    address stranger = makeAddr("stranger");

    uint256 constant BUDGET = 5_000_000;

    function setUp() public {
        vm.warp(1_700_000_000);
        usdc = new MockUSDC();
        commerce = new MockBnbCommerce(address(usdc));
        router = new JudgeRouter(address(commerce));
        policy = new ApproveEverythingPolicy();
        router.setPolicyWhitelist(address(policy), true);
        usdc.mint(client, 100e6);
        vm.prank(client);
        usdc.approve(address(commerce), type(uint256).max);
    }

    function _openJob() internal returns (uint256 jobId) {
        vm.prank(client);
        jobId = commerce.createJob(provider, address(router), block.timestamp + 7 days, "job", address(router));
    }

    function _submittedJob() internal returns (uint256 jobId) {
        jobId = _openJob();
        vm.prank(client);
        router.registerJob(jobId, address(policy));
        vm.prank(provider);
        commerce.setBudget(jobId, BUDGET, "");
        vm.prank(client);
        commerce.fund(jobId, BUDGET, "");
        vm.prank(provider);
        commerce.submit(jobId, keccak256("deliverable"), "");
    }

    function test_setPolicyWhitelist_onlyTheOwner() public {
        address other = address(new ApproveEverythingPolicy());
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        router.setPolicyWhitelist(other, true);
        assertFalse(router.policyWhitelist(other));
    }

    function test_setPolicyWhitelist_announcesTheChange() public {
        vm.expectEmit(true, true, true, true, address(router));
        emit JudgeRouter.PolicyWhitelisted(address(policy), false);
        router.setPolicyWhitelist(address(policy), false);
    }

    function test_registerJob_announcesThePolicyAndClient() public {
        uint256 jobId = _openJob();
        vm.expectEmit(true, true, true, true, address(router));
        emit JudgeRouter.JobRegistered(jobId, address(policy), client);
        vm.prank(client);
        router.registerJob(jobId, address(policy));
    }

    function test_settle_announcesTheJobsFinalStatus() public {
        uint256 jobId = _submittedJob();
        vm.expectEmit(true, true, true, true, address(router));
        emit JudgeRouter.JobFinalised(jobId, uint8(IBnbCommerce.JobStatus.Completed));
        router.settle(jobId, "");
    }

    function test_markExpired_announcesTheExpiredStatus() public {
        uint256 jobId = _submittedJob();
        vm.warp(block.timestamp + 8 days);
        commerce.claimRefund(jobId);
        vm.expectEmit(true, true, true, true, address(router));
        emit JudgeRouter.JobFinalised(jobId, uint8(IBnbCommerce.JobStatus.Expired));
        router.markExpired(jobId);
    }

    /// The kernel calls back while a job is being settled, settling another job.
    function test_settle_cannotBeReenteredFromTheKernel() public {
        ReenteringBnbCommerce kernel = new ReenteringBnbCommerce();
        JudgeRouter r = new JudgeRouter(address(kernel));
        r.setPolicyWhitelist(address(policy), true);
        for (uint256 id = 1; id <= 2; id++) {
            kernel.setJob(id, client, address(r), IBnbCommerce.JobStatus.Open);
            vm.prank(client);
            r.registerJob(id, address(policy));
            kernel.setStatus(id, IBnbCommerce.JobStatus.Submitted);
        }
        kernel.arm(address(r), abi.encodeCall(JudgeRouter.settle, (2, bytes(""))));

        vm.prank(stranger);
        r.settle(1, "");

        assertTrue(kernel.reentered(), "the kernel called back inside the settlement");
        assertFalse(kernel.reenterOk(), "a nested settle is refused");
        assertEq(bytes4(kernel.reenterRet()), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(uint8(kernel.getJob(1).status), uint8(IBnbCommerce.JobStatus.Completed));
        assertEq(uint8(kernel.getJob(2).status), uint8(IBnbCommerce.JobStatus.Submitted), "inner job untouched");
    }
}

/*//////////////////////////////////////////////////////////////
                        JudgeDeterministicPolicy
//////////////////////////////////////////////////////////////*/

contract JudgeDeterministicPolicyMutationKillsTest is Test {
    MockUSDC usdc;
    MockBnbCommerce commerce;
    JudgeRouter router;
    JudgeDeterministicPolicy policy;

    address guardian = makeAddr("guardian");
    uint256 signerKey = 0xA11CE;
    address signer = vm.addr(signerKey);
    address client = makeAddr("client");
    address provider = makeAddr("provider");
    address stranger = makeAddr("stranger");

    bytes32 constant CRITERIA = keccak256("criteria-json-v1");
    bytes32 constant DELIVERABLE = keccak256("manifest-canonical-json");

    function setUp() public {
        vm.warp(1_700_000_000);
        usdc = new MockUSDC();
        commerce = new MockBnbCommerce(address(usdc));
        router = new JudgeRouter(address(commerce));
        policy = new JudgeDeterministicPolicy(address(router), address(commerce), guardian, _signers());
        router.setPolicyWhitelist(address(policy), true);
    }

    function _signers() internal view returns (address[] memory s) {
        s = new address[](1);
        s[0] = signer;
    }

    function test_constructor_refusesEachZeroAddressOnItsOwn() public {
        vm.expectRevert(JudgeDeterministicPolicy.ZeroAddress.selector);
        new JudgeDeterministicPolicy(address(0), address(commerce), guardian, _signers());
        vm.expectRevert(JudgeDeterministicPolicy.ZeroAddress.selector);
        new JudgeDeterministicPolicy(address(router), address(0), guardian, _signers());
        vm.expectRevert(JudgeDeterministicPolicy.ZeroAddress.selector);
        new JudgeDeterministicPolicy(address(router), address(commerce), address(0), _signers());
    }

    function test_constructor_announcesEachInitialSigner() public {
        address next = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectEmit(true, true, true, true, next);
        emit JudgeDeterministicPolicy.SignerUpdated(signer, true);
        new JudgeDeterministicPolicy(address(router), address(commerce), guardian, _signers());
    }

    function test_onSubmitted_announcesTheDeliverable() public {
        vm.expectEmit(true, true, true, true, address(policy));
        emit JudgeDeterministicPolicy.SubmissionRecorded(9, DELIVERABLE);
        vm.prank(address(router));
        policy.onSubmitted(9, DELIVERABLE, "");
    }

    function test_registerCriteria_announcesTheHash() public {
        vm.prank(client);
        uint256 jobId = commerce.createJob(provider, address(router), block.timestamp + 7 days, "job", address(router));
        vm.prank(client);
        router.registerJob(jobId, address(policy));
        vm.expectEmit(true, true, true, true, address(policy));
        emit JudgeDeterministicPolicy.CriteriaRegistered(jobId, CRITERIA);
        vm.prank(signer);
        policy.registerCriteria(jobId, CRITERIA);
    }

    function test_setSigner_announcesTheChange() public {
        address next = makeAddr("nextSigner");
        vm.expectEmit(true, true, true, true, address(policy));
        emit JudgeDeterministicPolicy.SignerUpdated(next, true);
        policy.setSigner(next, true);
    }

    function test_setGuardian_onlyTheOwner() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        policy.setGuardian(stranger);
        assertEq(policy.guardian(), guardian);
    }

    function test_setGuardian_refusesZero_andMovesTheRoleToARealAddress() public {
        vm.expectRevert(JudgeDeterministicPolicy.ZeroAddress.selector);
        policy.setGuardian(address(0));

        address next = makeAddr("nextGuardian");
        vm.expectEmit(true, true, true, true, address(policy));
        emit JudgeDeterministicPolicy.GuardianUpdated(next);
        policy.setGuardian(next);
        assertEq(policy.guardian(), next);
    }

    function test_setPaused_announcesTheState() public {
        vm.expectEmit(true, true, true, true, address(policy));
        emit JudgeDeterministicPolicy.Paused(true);
        vm.prank(guardian);
        policy.setPaused(true);
    }
}
