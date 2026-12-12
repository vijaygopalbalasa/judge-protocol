// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import "../src/JudgeArbitrator.sol";
import "../src/interfaces/IBountyAdapter.sol";

/// @dev A minimal adapter: enough surface for JudgeArbitrator, with a switch that makes it call back into a target
///      while the arbitrator is mid-call (to show what a re-entrant adapter can and cannot do).
contract ReviewAdapter is IBountyAdapter {
    address public poster = address(0xB0B);
    bool public inDispute = true;
    bool public resolved;
    string public sub;
    string public desc;

    address public arbitratorAddr;
    address public pending;
    bool public failAccept;
    uint256 public resolveCalls;

    address public reenterTarget;
    bytes public reenterData;
    bool public reenterOk;
    bytes public reenterRet;

    function setBounty(address p, bool d, bool r, string calldata s, string calldata ds) external {
        poster = p;
        inDispute = d;
        resolved = r;
        sub = s;
        desc = ds;
    }

    function setFailAccept(bool f) external {
        failAccept = f;
    }

    function setReenter(address target, bytes calldata data) external {
        reenterTarget = target;
        reenterData = data;
    }

    function bounties(uint256 jobId) external view returns (BountyMeta memory m) {
        m.jobId = jobId;
        m.poster = poster;
        m.inDispute = inDispute;
        m.resolved = resolved;
        m.submittedResultHash = sub;
        m.ipfsDescHash = desc;
        m.tags = new string[](0);
    }

    function resolveDispute(uint256, bool, string calldata, uint8) external {
        resolveCalls++;
    }

    function transferArbitrator(address next) external {
        pending = next;
        _maybeReenter();
    }

    function acceptArbitrator() external {
        require(!failAccept, "no");
        _maybeReenter();
    }

    function arbitrator() external view returns (address) {
        return arbitratorAddr;
    }

    function pendingArbitrator() external view returns (address) {
        return pending;
    }

    function _maybeReenter() internal {
        if (reenterTarget != address(0)) {
            (reenterOk, reenterRet) = reenterTarget.call(reenterData);
        }
    }
}

/// @notice Olympix pre-audit review tests for JudgeArbitrator. Every test name carries the finding ID it covers.
contract OlympixReviewArbitratorTest is Test {
    ReviewAdapter adapter;
    JudgeArbitrator arb;

    address principal = makeAddr("principal");
    uint256 signerKey = 0xA11CE;
    address signer = vm.addr(signerKey);

    string constant SUB = "ipfs://result";
    string constant DESC = "ipfs://description";
    string constant CID = "ipfs://ruling";

    function setUp() public {
        vm.warp(1_780_000_000);
        adapter = new ReviewAdapter();
        adapter.setBounty(address(0xB0B), true, false, SUB, DESC);
        arb = _deploy();
    }

    function _deploy() internal returns (JudgeArbitrator a) {
        address[] memory signers = new address[](1);
        signers[0] = signer;
        a = new JudgeArbitrator(address(adapter), principal, signers);
    }

    function _ruling(uint64 issuedAt) internal pure returns (JudgeArbitrator.Ruling memory) {
        return JudgeArbitrator.Ruling({
            jobId: 1, submissionHash: keccak256(bytes(SUB)), descriptionHash: keccak256(bytes(DESC)),
            payProvider: true, rulingCid: CID, reputationPenalty: 0, issuedAt: issuedAt
        });
    }

    function _sig(JudgeArbitrator.Ruling memory r) internal view returns (bytes memory) {
        (uint8 v, bytes32 rr, bytes32 s) = vm.sign(signerKey, arb.rulingDigest(r));
        return abi.encodePacked(rr, s, v);
    }

    function _now() internal view returns (uint64) {
        return uint64(block.timestamp);
    }

    function _expectRuling(JudgeArbitrator.Ruling memory r, bytes4 err) internal {
        bytes memory sig = _sig(r);
        vm.expectRevert(err);
        arb.resolve(r, sig);
    }

    /* ------------------------------ F-01 ------------------------------- */

    function test_F01_arbitratorSubmissionMismatchCarriesOnlyASelector() public {
        adapter.setBounty(address(0xB0B), true, false, "ipfs://something-else", DESC);
        JudgeArbitrator.Ruling memory r = _ruling(_now());
        (bool ok, bytes memory ret) = address(arb).call(abi.encodeCall(JudgeArbitrator.resolve, (r, _sig(r))));
        assertFalse(ok);
        assertEq(ret.length, 4, "no context parameters");
        assertEq(bytes4(ret), JudgeArbitrator.SubmissionMismatch.selector);
    }

    /* --------------------------- F-05 / F-16 --------------------------- */

    function test_F05_genesisTimestampStillActivatesInitialSigners() public {
        vm.warp(0);
        JudgeArbitrator a = _deploy();
        assertEq(a.signerActiveFrom(signer), 1, "0 is reserved for 'not a signer', so genesis maps to 1");
        assertFalse(a.isActiveSigner(signer));
        vm.warp(1);
        assertTrue(a.isActiveSigner(signer));
    }

    function test_F16_initialSignersAreActiveAtOnceAndLaterOnesWait() public {
        assertEq(arb.signerActiveFrom(signer), block.timestamp);
        assertTrue(arb.isActiveSigner(signer));
        address later = makeAddr("later");
        arb.addSigner(later);
        assertEq(arb.signerActiveFrom(later), block.timestamp + arb.SIGNER_DELAY());
        assertFalse(arb.isActiveSigner(later));
    }

    /* ------------------------------ F-17 ------------------------------- */

    function test_F17_aNewSignerCountsFromExactlyTheDelayAndNeverBefore() public {
        address later = makeAddr("later");
        arb.addSigner(later);
        uint256 activeFrom = arb.signerActiveFrom(later);
        vm.warp(activeFrom - 1);
        assertFalse(arb.isActiveSigner(later));
        vm.warp(activeFrom);
        assertTrue(arb.isActiveSigner(later));
        assertFalse(arb.isActiveSigner(makeAddr("stranger")));
        arb.removeSigner(later);
        assertFalse(arb.isActiveSigner(later), "removal is immediate");
    }

    /* ------------------------------ F-14 ------------------------------- */

    function test_F14_aRulingIsUsableForExactlyOneDay() public {
        JudgeArbitrator.Ruling memory r = _ruling(uint64(block.timestamp - 1 days - 1));
        _expectRuling(r, JudgeArbitrator.StaleRuling.selector);
        r = _ruling(_now() + 1);
        _expectRuling(r, JudgeArbitrator.FutureRuling.selector);
        r = _ruling(uint64(block.timestamp - 1 days));
        arb.resolve(r, _sig(r));
        assertEq(adapter.resolveCalls(), 1);
    }

    /* ------------------------------ F-07 ------------------------------- */

    /// tryRecover's third return value is deliberately ignored: every bad signature ends in BadSignature, never a panic.
    function test_F07_everyMalformedSignatureIsBadSignature() public {
        JudgeArbitrator.Ruling memory r = _ruling(_now());
        bytes[3] memory bad = [bytes(hex"1234"), new bytes(65), new bytes(0)];
        for (uint256 i = 0; i < bad.length; i++) {
            vm.expectRevert(JudgeArbitrator.BadSignature.selector);
            arb.resolve(r, bad[i]);
        }
        (uint8 v, bytes32 rr, bytes32 s) = vm.sign(0xBAD, arb.rulingDigest(r)); // a key that is not a signer
        vm.expectRevert(JudgeArbitrator.BadSignature.selector);
        arb.resolve(r, abi.encodePacked(rr, s, v));
        assertEq(adapter.resolveCalls(), 0);
    }

    /* ------------------------------ F-09 ------------------------------- */

    /// handBack sets handingBack before the adapter call, so an adapter that calls back cannot get a ruling applied.
    function test_F09_handBackBlocksRulingsBeforeItCallsTheAdapter() public {
        JudgeArbitrator.Ruling memory r = _ruling(_now());
        adapter.setReenter(address(arb), abi.encodeCall(JudgeArbitrator.resolve, (r, _sig(r))));
        vm.prank(principal);
        arb.handBack(makeAddr("next"));
        assertFalse(adapter.reenterOk(), "re-entrant ruling refused");
        assertEq(bytes4(adapter.reenterRet()), JudgeArbitrator.HandingBack.selector);
        assertEq(adapter.resolveCalls(), 0);
        assertTrue(arb.handingBack());
    }

    /* ------------------------------ F-12 ------------------------------- */

    /// acceptRole clears handingBack before the adapter call, but a failing adapter call rolls the whole call back.
    function test_F12_aFailedAcceptKeepsRulingsBlockedAndASuccessfulOneClearsThem() public {
        vm.prank(principal);
        arb.handBack(makeAddr("next"));
        assertTrue(arb.handingBack());

        adapter.setFailAccept(true);
        vm.prank(principal);
        vm.expectRevert(bytes("no"));
        arb.acceptRole();
        assertTrue(arb.handingBack(), "state rolled back with the failed call");

        adapter.setFailAccept(false);
        vm.expectEmit(false, false, false, false, address(arb));
        emit JudgeArbitrator.RoleAccepted();
        vm.prank(principal);
        arb.acceptRole();
        assertFalse(arb.handingBack());
    }

    /* ------------------------------ F-20 ------------------------------- */

    /// resolve has many branches; each invalid input ends in its own named error and a valid one settles.
    function test_F20_resolveRejectsEachInvalidInputWithItsOwnError() public {
        JudgeArbitrator.Ruling memory r = _ruling(_now());

        r.rulingCid = "";
        _expectRuling(r, JudgeArbitrator.BadRulingCid.selector);
        r.rulingCid = string(new bytes(97));
        _expectRuling(r, JudgeArbitrator.BadRulingCid.selector);
        r = _ruling(_now());
        r.reputationPenalty = 101;
        _expectRuling(r, JudgeArbitrator.PenaltyTooHigh.selector);

        r = _ruling(_now());
        arb.setPaused(true);
        _expectRuling(r, JudgeArbitrator.Paused_.selector);
        arb.setPaused(false);

        adapter.setBounty(address(0), true, false, SUB, DESC);
        _expectRuling(r, JudgeArbitrator.UnknownBounty.selector);
        adapter.setBounty(address(0xB0B), false, false, SUB, DESC);
        _expectRuling(r, JudgeArbitrator.NotInDispute.selector);
        adapter.setBounty(address(0xB0B), true, true, SUB, DESC);
        _expectRuling(r, JudgeArbitrator.NotInDispute.selector);
        adapter.setBounty(address(0xB0B), true, false, "other", DESC);
        _expectRuling(r, JudgeArbitrator.SubmissionMismatch.selector);
        adapter.setBounty(address(0xB0B), true, false, SUB, "other");
        _expectRuling(r, JudgeArbitrator.DescriptionMismatch.selector);

        adapter.setBounty(address(0xB0B), true, false, SUB, DESC);
        arb.resolve(r, _sig(r));
        assertEq(adapter.resolveCalls(), 1);
    }
}
