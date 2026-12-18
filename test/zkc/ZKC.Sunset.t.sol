// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Test.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {ZKC, PoVWSunset} from "../../src/ZKC.sol";
import {IZKC} from "../../src/interfaces/IZKC.sol";
import {ZKCOriginal} from "../reference/ZKCOriginal.sol";
import {veZKC} from "../../src/veZKC.sol";
import {StakingRewards} from "../../src/rewards/StakingRewards.sol";
import {SupplyCalculator} from "../../src/calculators/SupplyCalculator.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

contract ZKCSunsetTest is Test {
    uint256 constant T = 1793836800;
    uint256 constant START = 1757536895;
    uint256 constant CUTOFF_EPOCH = 210;
    uint256 constant ST = 1798848000;
    uint256 constant STAKING_CUTOFF_EPOCH = 239;
    address owner = makeAddr("owner");
    address user;
    uint256 constant USER_KEY = 0xbeef;
    address minter = makeAddr("minter");
    ZKC token;
    ZKC original;
    veZKC stake;
    veZKC originalStake;
    StakingRewards rewards;
    StakingRewards originalRewards;

    function setUp() public {
        user = vm.addr(USER_KEY);
        vm.warp(START);
        (token, stake, rewards) = deploySystem();
        (original, originalStake, originalRewards) = deploySystem();
        vm.warp(START + 1);
        vm.startPrank(user);
        token.approve(address(stake), type(uint256).max);
        original.approve(address(originalStake), type(uint256).max);
        stake.stake(1_000_000 ether);
        originalStake.stake(1_000_000 ether);
        vm.stopPrank();
    }

    function deploySystem() internal returns (ZKC t, veZKC v, StakingRewards r) {
        ZKCOriginal implementation = new ZKCOriginal();
        t = ZKC(
            address(
                new ERC1967Proxy(
                    address(implementation),
                    abi.encodeCall(ZKCOriginal.initialize, (minter, address(0x1002), 1_000_000_000 ether, 0, owner))
                )
            )
        );
        vm.startPrank(owner);
        t.initializeV2();
        t.initializeV3();
        v = veZKC(
            address(new ERC1967Proxy(address(new veZKC()), abi.encodeCall(veZKC.initialize, (address(t), owner))))
        );
        r = StakingRewards(
            address(
                new ERC1967Proxy(
                    address(new StakingRewards()),
                    abi.encodeCall(StakingRewards.initialize, (address(t), address(v), owner))
                )
            )
        );
        t.grantRole(t.POVW_MINTER_ROLE(), minter);
        t.grantRole(t.STAKING_MINTER_ROLE(), address(r));
        vm.stopPrank();
        address[] memory recipients = new address[](1);
        uint256[] memory amounts = new uint256[](1);
        recipients[0] = user;
        amounts[0] = 1_000_000_000 ether;
        vm.prank(minter);
        t.initialMint(recipients, amounts);
    }

    function upgrade() internal {
        ZKC implementation = new ZKC();
        vm.prank(owner);
        token.upgradeToAndCall(address(implementation), "");
    }

    function stakingTotal(uint256 epoch, uint256 cutoff) internal view returns (uint256) {
        return original.getTotalStakingEmissionsAtEpochStart(epoch > cutoff ? cutoff : epoch);
    }

    function stakingEmission(uint256 epoch, uint256 cutoff) internal returns (uint256) {
        return epoch < cutoff ? original.getStakingEmissionsForEpoch(epoch) : 0;
    }

    function testUpgradePreservesStateAndPreCutoffBehavior() public {
        vm.warp(T - 1);
        vm.prank(minter);
        token.mintPoVWRewardsForRecipient(user, 10 ether);
        uint256 balance = token.balanceOf(user);
        uint256 supply = token.claimedTotalSupply();
        uint256 allowance = token.allowance(user, address(stake));
        uint256 theoretical = token.totalSupply();
        upgrade();
        assertEq(token.balanceOf(user), balance);
        assertEq(token.claimedTotalSupply(), supply);
        assertEq(token.totalSupply(), theoretical);
        assertEq(token.allowance(user, address(stake)), allowance);
        assertEq(token.nonces(user), 0);
        assertEq(token.epoch0StartTime(), START);
        assertEq(token.poVWClaimed(), 10 ether);
        assertTrue(token.hasRole(token.POVW_MINTER_ROLE(), minter));
        assertTrue(token.hasRole(token.STAKING_MINTER_ROLE(), address(rewards)));
        vm.prank(minter);
        token.mintPoVWRewardsForRecipient(user, 1 ether);
        assertEq(token.poVWClaimed(), 11 ether);
    }

    function testPoVWMintsRevertAtAndAfterCutoffEvenForOldBudgetOrZeroAmount() public {
        upgrade();
        vm.warp(T - 1);
        vm.prank(minter);
        token.mintPoVWRewardsForRecipient(user, 1 ether);
        uint256 claimed = token.poVWClaimed();
        for (uint256 i; i < 2; ++i) {
            vm.warp(T + i);
            vm.startPrank(minter);
            vm.expectRevert(PoVWSunset.selector);
            token.mintPoVWRewardsForRecipient(user, 1 ether);
            vm.expectRevert(PoVWSunset.selector);
            token.mintPoVWRewardsForRecipient(user, 0);
            vm.stopPrank();
            assertEq(token.poVWClaimed(), claimed);
        }
    }

    function testFuzzStakingAndSupplyCurve(uint16 rawEpoch) public {
        uint256 epoch = bound(uint256(rawEpoch), 0, 5000);
        upgrade();
        uint256 expectedPoVW = original.getTotalPoVWEmissionsAtEpochStart(epoch > CUTOFF_EPOCH ? CUTOFF_EPOCH : epoch);
        assertEq(token.getTotalPoVWEmissionsAtEpochStart(epoch), expectedPoVW);
        uint256 expectedStaking = stakingTotal(epoch, STAKING_CUTOFF_EPOCH);
        uint256 expectedStakingEmission = stakingEmission(epoch, STAKING_CUTOFF_EPOCH);
        assertEq(token.getTotalStakingEmissionsAtEpochStart(epoch), expectedStaking);
        assertEq(token.getStakingEmissionsForEpoch(epoch), expectedStakingEmission);
        assertEq(
            token.getPoVWEmissionsForEpoch(epoch), epoch < CUTOFF_EPOCH ? original.getPoVWEmissionsForEpoch(epoch) : 0
        );
        assertEq(token.getSupplyAtEpochStart(epoch), token.INITIAL_SUPPLY() + expectedPoVW + expectedStaking);
        assertEq(token.getEmissionsForEpoch(epoch), token.getPoVWEmissionsForEpoch(epoch) + expectedStakingEmission);
        if (epoch <= CUTOFF_EPOCH) assertEq(token.getSupplyAtEpochStart(epoch), original.getSupplyAtEpochStart(epoch));
    }

    function testRealOldAndNewStakingClaimsRemainIdentical() public {
        upgrade();
        vm.warp(T + 10 days);
        uint256[] memory epochs = new uint256[](4);
        epochs[0] = 181;
        epochs[1] = 182;
        epochs[2] = 209;
        epochs[3] = 212;
        vm.prank(user);
        uint256 expected = originalRewards.claimRewards(epochs);
        vm.prank(user);
        uint256 actual = rewards.claimRewards(epochs);
        assertGt(actual, 0);
        assertEq(actual, expected);
        assertEq(token.stakingClaimed(), original.stakingClaimed());
        assertEq(token.balanceOf(user), original.balanceOf(user));
    }

    function testWithdrawalInitiatedBeforeCutoffCompletesAfterUpgrade() public {
        vm.warp(T - 2 days);
        initiateBoth();
        upgrade();
        vm.warp(T + 30 days);
        completeBoth();
    }

    function testWithdrawalInitiatedAfterCutoffRemainsIdentical() public {
        upgrade();
        vm.warp(T);
        initiateBoth();
        vm.warp(T + 30 days);
        completeBoth();
    }

    function initiateBoth() internal {
        vm.startPrank(user);
        stake.initiateUnstake();
        originalStake.initiateUnstake();
        vm.stopPrank();
    }

    function completeBoth() internal {
        uint256 beforeBalance = token.balanceOf(user);
        vm.startPrank(user);
        stake.completeUnstake();
        originalStake.completeUnstake();
        vm.stopPrank();
        assertEq(token.balanceOf(user) - beforeBalance, 1_000_000 ether);
        assertEq(token.balanceOf(user), original.balanceOf(user));
    }

    function testSupplyCalculatorAndPostCutoffGrowth() public {
        upgrade();
        SupplyCalculator c = SupplyCalculator(
            address(
                new ERC1967Proxy(
                    address(new SupplyCalculator()),
                    abi.encodeCall(SupplyCalculator.initialize, (address(token), 0, owner))
                )
            )
        );
        vm.warp(T);
        uint256 budget = token.getTotalPoVWEmissionsAtEpochStart(token.getCurrentEpoch());
        uint256 supply = token.totalSupply();
        uint256 stakingBudget = token.getTotalStakingEmissionsAtEpochStart(token.getCurrentEpoch());
        vm.warp(T + 365 days);
        assertEq(c.totalSupply(), token.totalSupply());
        assertEq(c.totalSupplyAtTimestamp(block.timestamp), token.totalSupply());
        assertEq(token.getTotalPoVWEmissionsAtEpochStart(token.getCurrentEpoch()), budget);
        assertEq(
            token.totalSupply() - supply,
            token.getTotalStakingEmissionsAtEpochStart(token.getCurrentEpoch()) - stakingBudget
        );
        assertEq(c.claimedTotalSupply(), token.claimedTotalSupply());
        // T + 365 days is past the staking cutoff: supply grew up to epoch 239 and then stopped.
        assertGt(token.totalSupply(), supply);
        assertEq(token.totalSupply(), token.getSupplyAtEpochStart(STAKING_CUTOFF_EPOCH));
        uint256 roundedSupply = c.totalSupplyAmountRounded();
        assertEq(roundedSupply, 1_083_140_992);
        assertEq(roundedSupply - token.INITIAL_SUPPLY() / 1e18, 83_140_992);
        vm.warp(T + 3650 days);
        assertEq(c.totalSupply(), token.getSupplyAtEpochStart(STAKING_CUTOFF_EPOCH));
    }

    function testUnauthorizedUpgradeAndReinitializationRejected() public {
        ZKC implementation = new ZKC();
        bytes32 adminRole = token.ADMIN_ROLE();
        vm.prank(user);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, user, adminRole)
        );
        token.upgradeToAndCall(address(implementation), "");
        upgrade();
        vm.prank(owner);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        token.initializeV3();
    }

    function testDeterministicEpochAndYearBoundaries() public {
        upgrade();
        for (uint256 year; year <= 12; ++year) {
            uint256 boundary = year * 182;
            for (uint256 offset; offset < 3; ++offset) {
                uint256 epoch = boundary + offset;
                if (boundary > 0) epoch -= 1;
                assertEq(token.getTotalStakingEmissionsAtEpochStart(epoch), stakingTotal(epoch, STAKING_CUTOFF_EPOCH));
                assertEq(token.getStakingEmissionsForEpoch(epoch), stakingEmission(epoch, STAKING_CUTOFF_EPOCH));
            }
        }
        assertGt(token.getPoVWEmissionsForEpoch(209), 0);
        assertEq(token.getPoVWEmissionsForEpoch(210), 0);
        assertEq(token.getPoVWEmissionsForEpoch(211), 0);
        assertEq(token.getTotalPoVWEmissionsAtEpochStart(210), token.getTotalPoVWEmissionsAtEpochStart(211));
    }

    function testOriginalTransientCachePrimedBeforeUpgrade() public {
        uint256 expectedStaking = original.getStakingEmissionsForEpoch(211);
        token.getEmissionsForEpoch(211);
        token.getEmissionsForEpoch(212);
        upgrade();
        assertEq(token.getPoVWEmissionsForEpoch(211), 0);
        assertEq(token.getEmissionsForEpoch(211), expectedStaking);
        assertEq(token.getStakingEmissionsForEpoch(212), original.getStakingEmissionsForEpoch(212));
    }

    function permitToken(ZKC t) internal {
        uint256 deadline = T + 1 days;
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                user,
                address(0xcafe),
                100 ether,
                t.nonces(user),
                deadline
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", t.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 sigS) = vm.sign(USER_KEY, digest);
        t.permit(user, address(0xcafe), 100 ether, deadline, v, r, sigS);
    }

    function testNonzeroPermitNonceTransfersAndBurnsSurviveUpgrade() public {
        permitToken(token);
        permitToken(original);
        upgrade();
        vm.warp(T);
        assertEq(token.nonces(user), 1);
        assertEq(token.allowance(user, address(0xcafe)), 100 ether);
        vm.startPrank(address(0xcafe));
        token.transferFrom(user, address(0x1234), 10 ether);
        original.transferFrom(user, address(0x1234), 10 ether);
        vm.stopPrank();
        vm.startPrank(user);
        token.transfer(address(0x1234), 5 ether);
        original.transfer(address(0x1234), 5 ether);
        token.burn(20 ether);
        original.burn(20 ether);
        vm.stopPrank();
        assertEq(token.balanceOf(user), original.balanceOf(user));
        assertEq(token.balanceOf(address(0x1234)), original.balanceOf(address(0x1234)));
        assertEq(token.claimedTotalSupply(), original.claimedTotalSupply());
    }

    function testDelegationAndThirtyDayWithdrawalBoundaryUnchanged() public {
        vm.prank(user);
        stake.delegateRewards(address(0xcafe));
        upgrade();
        vm.warp(T);
        vm.startPrank(user);
        vm.expectRevert();
        stake.initiateUnstake();
        stake.delegateRewards(user);
        stake.initiateUnstake();
        vm.warp(T + 30 days - 1);
        vm.expectRevert();
        stake.completeUnstake();
        vm.warp(T + 30 days);
        uint256 beforeBalance = token.balanceOf(user);
        stake.completeUnstake();
        vm.stopPrank();
        assertEq(token.balanceOf(user) - beforeBalance, 1_000_000 ether);
    }

    function testPriorClaimsStayClaimedAfterUpgrade() public {
        vm.warp(START + 5 days);
        uint256[] memory epochs = new uint256[](1);
        epochs[0] = 1;
        vm.prank(user);
        uint256 expected = originalRewards.claimRewards(epochs);
        vm.prank(user);
        assertEq(rewards.claimRewards(epochs), expected);
        uint256 claimed = token.stakingClaimed();
        upgrade();
        vm.warp(T + 3 days);
        assertEq(token.stakingClaimed(), claimed);
        vm.prank(user);
        vm.expectRevert();
        rewards.claimRewards(epochs);
        epochs[0] = 210;
        vm.prank(user);
        expected = originalRewards.claimRewards(epochs);
        vm.prank(user);
        assertEq(rewards.claimRewards(epochs), expected);
    }

    function testUnstartedEpochsRetainOriginalSupplyReporting() public {
        token = ZKC(
            address(
                new ERC1967Proxy(
                    address(new ZKC()),
                    abi.encodeCall(ZKC.initialize, (minter, address(0x1002), 1_000_000_000 ether, 0, owner))
                )
            )
        );
        assertEq(token.epoch0StartTime(), 0);
        assertEq(token.getSupplyAtEpochStart(300), original.getSupplyAtEpochStart(300));
        vm.prank(owner);
        token.initializeV2();
        assertEq(token.epoch0StartTime(), type(uint256).max);
        assertEq(token.getSupplyAtEpochStart(300), original.getSupplyAtEpochStart(300));
    }

    function testEpochsStartingAtOrAfterCutoffHaveNoPoVWBudget() public {
        for (uint256 i; i < 2; ++i) {
            vm.warp(T + i);
            (token,,) = deploySystem();
            upgrade();
            assertEq(token.getTotalPoVWEmissionsAtEpochStart(300), 0);
            assertEq(token.getPoVWEmissionsForEpoch(0), 0);
            // These deployments start 58 days before the staking cutoff.
            assertEq(token.getStakingEmissionsForEpoch(0), original.getStakingEmissionsForEpoch(0));
            assertEq(token.getStakingEmissionsForEpoch(300), 0);
        }
    }

    function testFullAvailablePoVWBudgetCanBeMintedUntilCutoff() public {
        upgrade();
        vm.warp(T - 1);
        uint256 budget = token.getTotalPoVWEmissionsAtEpochStart(token.getCurrentEpoch());
        vm.startPrank(minter);
        token.mintPoVWRewardsForRecipient(user, budget);
        vm.expectRevert();
        token.mintPoVWRewardsForRecipient(user, 1);
        vm.warp(T);
        vm.expectRevert(PoVWSunset.selector);
        token.mintPoVWRewardsForRecipient(user, 0);
        vm.stopPrank();
        assertEq(token.poVWClaimed(), budget);
    }

    function testFuzzCutoffWithDifferentEpochStarts(uint16 rawCutoffEpoch, uint32 rawOffset, uint16 rawEpoch) public {
        uint256 cutoffEpoch = bound(uint256(rawCutoffEpoch), 0, 5000);
        uint256 offset = bound(uint256(rawOffset), 0, 2 days - 1);
        uint256 epoch = bound(uint256(rawEpoch), 0, 10000);
        checkCutoffForEpochStart(T - cutoffEpoch * 2 days - offset, cutoffEpoch, epoch);
    }

    function testCutoffOnEpochBoundaryAndOneSecondEitherSide() public {
        for (uint256 i; i < 3; ++i) {
            checkCutoffForEpochStart(T - CUTOFF_EPOCH * 2 days - 1 + i, i == 2 ? 209 : 210, 210);
        }
    }

    function checkCutoffForEpochStart(uint256 start, uint256 cutoffEpoch, uint256 epoch) internal {
        vm.warp(start);
        (token,,) = deploySystem();
        upgrade();

        uint256 cappedEpoch = epoch < cutoffEpoch ? epoch : cutoffEpoch;
        assertEq(
            token.getTotalPoVWEmissionsAtEpochStart(epoch), original.getTotalPoVWEmissionsAtEpochStart(cappedEpoch)
        );
        assertEq(
            token.getPoVWEmissionsForEpoch(epoch), epoch < cutoffEpoch ? original.getPoVWEmissionsForEpoch(epoch) : 0
        );
        uint256 stakingCutoff = (ST - start) / 2 days;
        assertEq(token.getStakingEmissionsForEpoch(epoch), stakingEmission(epoch, stakingCutoff));
        assertEq(
            token.getSupplyAtEpochStart(epoch),
            original.INITIAL_SUPPLY() + original.getTotalPoVWEmissionsAtEpochStart(cappedEpoch)
                + stakingTotal(epoch, stakingCutoff)
        );
        if (start < T) {
            vm.warp(T - 1);
            uint256 budget = original.getTotalPoVWEmissionsAtEpochStart(token.getCurrentEpoch());
            vm.prank(minter);
            token.mintPoVWRewardsForRecipient(user, budget);
            assertEq(token.poVWClaimed(), budget);
        }
        vm.warp(T);
        assertEq(token.getCurrentEpoch(), cutoffEpoch);
        assertEq(token.getPoVWEmissionsForEpoch(cutoffEpoch), 0);
        vm.prank(minter);
        vm.expectRevert(PoVWSunset.selector);
        token.mintPoVWRewardsForRecipient(user, 0);
    }

    function testFullStakingBudgetIdenticalUntilCutoffThenFrozen() public {
        vm.startPrank(owner);
        token.grantRole(token.STAKING_MINTER_ROLE(), minter);
        original.grantRole(original.STAKING_MINTER_ROLE(), minter);
        vm.stopPrank();
        upgrade();
        uint256[6] memory timestamps =
            [T - 1, T, T + 1, START + 211 * 2 days, START + 238 * 2 days, START + STAKING_CUTOFF_EPOCH * 2 days];
        for (uint256 i; i < timestamps.length; ++i) {
            vm.warp(timestamps[i]);
            uint256 budget = original.getTotalStakingEmissionsAtEpochStart(original.getCurrentEpoch());
            uint256 remaining = budget - original.stakingClaimed();
            vm.startPrank(minter);
            original.mintStakingRewardsForRecipient(user, remaining);
            token.mintStakingRewardsForRecipient(user, remaining);
            vm.expectRevert(IZKC.TotalAllocationExceeded.selector);
            original.mintStakingRewardsForRecipient(user, 1);
            vm.expectRevert(IZKC.TotalAllocationExceeded.selector);
            token.mintStakingRewardsForRecipient(user, 1);
            vm.stopPrank();
            assertEq(token.stakingClaimed(), budget);
            assertEq(token.stakingClaimed(), original.stakingClaimed());
            assertEq(token.balanceOf(user), original.balanceOf(user));
            assertEq(token.claimedTotalSupply(), original.claimedTotalSupply());
            assertLe(token.claimedTotalSupply(), token.totalSupply());
        }
        // The original keeps growing. The upgraded budget stays at the epoch 239 total.
        uint256 frozen = token.stakingClaimed();
        assertEq(frozen, 22828240906698668139429451);
        uint256[3] memory later = [START + 240 * 2 days, START + 364 * 2 days, START + 1820 * 2 days];
        for (uint256 i; i < later.length; ++i) {
            vm.warp(later[i]);
            assertEq(token.getTotalStakingEmissionsAtEpochStart(token.getCurrentEpoch()), frozen);
            vm.startPrank(minter);
            original.mintStakingRewardsForRecipient(user, 1);
            vm.expectRevert(IZKC.TotalAllocationExceeded.selector);
            token.mintStakingRewardsForRecipient(user, 1);
            vm.stopPrank();
            assertEq(token.stakingClaimed(), frozen);
            assertLe(token.claimedTotalSupply(), token.totalSupply());
        }
    }

    function testStakingCutoffBoundaryMatchesMainnetSchedule() public {
        upgrade();
        assertEq(token.STAKING_SUNSET_TIMESTAMP(), ST);
        assertEq(token.getEpochStartTime(238), 1_798_663_295); // 2026-12-30 20:41:35 UTC
        assertEq(token.getEpochEndTime(238), 1_798_836_094); // 2027-01-01 20:41:34 UTC, inclusive
        assertEq(token.getStakingEmissionsForEpoch(237), original.getStakingEmissionsForEpoch(237));
        assertEq(token.getStakingEmissionsForEpoch(238), 94386436933005554807692);
        assertEq(token.getStakingEmissionsForEpoch(239), 0);
        assertEq(token.getStakingEmissionsForEpoch(240), 0);
        assertEq(token.getEmissionsForEpoch(239), 0);
        assertEq(token.getTotalStakingEmissionsAtEpochStart(238), original.getTotalStakingEmissionsAtEpochStart(238));
        assertEq(token.getTotalStakingEmissionsAtEpochStart(239), 22828240906698668139429451);
        assertEq(token.getTotalStakingEmissionsAtEpochStart(240), 22828240906698668139429451);
        assertEq(token.getTotalStakingEmissionsAtEpochStart(type(uint64).max), 22828240906698668139429451);
        assertEq(token.getSupplyAtEpochStart(239), 1083140992031818084647157448);
        assertEq(token.getSupplyAtEpochStart(5000), 1083140992031818084647157448);
        // totalSupply() stops moving once epoch 239 starts.
        vm.warp(START + 239 * 2 days - 1);
        assertLt(token.totalSupply(), 1083140992031818084647157448);
        vm.warp(START + 239 * 2 days);
        assertEq(token.totalSupply(), 1083140992031818084647157448);
        vm.warp(START + 5000 * 2 days);
        assertEq(token.totalSupply(), 1083140992031818084647157448);
    }

    function testStakingCutoffOnEpochBoundaryAndOneSecondEitherSide() public {
        for (uint256 i; i < 3; ++i) {
            vm.warp(ST - STAKING_CUTOFF_EPOCH * 2 days - 1 + i);
            (token,,) = deploySystem();
            upgrade();
            uint256 cutoff = i == 2 ? 238 : 239;
            assertGt(token.getStakingEmissionsForEpoch(cutoff - 1), 0);
            assertEq(token.getStakingEmissionsForEpoch(cutoff), 0);
            assertEq(
                token.getTotalStakingEmissionsAtEpochStart(cutoff + 1),
                original.getTotalStakingEmissionsAtEpochStart(cutoff)
            );
        }
        // A deployment whose epoch 0 starts at or after the cutoff never emits staking rewards.
        vm.warp(ST);
        (token,,) = deploySystem();
        upgrade();
        assertEq(token.getStakingEmissionsForEpoch(0), 0);
        assertEq(token.getTotalStakingEmissionsAtEpochStart(300), 0);
    }

    function testClaimsAcrossStakingCutoffPayOnlyEarlierEpochs() public {
        upgrade();
        // Installing early changes nothing for the epoch in progress.
        vm.warp(START + 225 * 2 days + 1);
        assertEq(rewards.getPendingRewards(user), originalRewards.getPendingRewards(user));
        assertGt(rewards.getPendingRewards(user), 0);

        vm.warp(START + 241 * 2 days);
        assertEq(rewards.getPendingRewards(user), 0);
        uint256[] memory epochs = new uint256[](4);
        epochs[0] = 237;
        epochs[1] = 238;
        epochs[2] = 239;
        epochs[3] = 240;
        uint256[] memory paid = new uint256[](2);
        paid[0] = 237;
        paid[1] = 238;
        vm.prank(user);
        uint256 expected = originalRewards.claimRewards(paid);
        vm.prank(user);
        uint256 actual = rewards.claimRewards(epochs);
        assertGt(actual, 0);
        assertEq(actual, expected);
        assertTrue(rewards.hasUserClaimedRewards(user, 239));

        // A claim made only of post-cutoff epochs mints nothing and does not revert.
        uint256 claimed = token.stakingClaimed();
        uint256[] memory late = new uint256[](1);
        late[0] = 241;
        vm.warp(START + 300 * 2 days);
        vm.prank(user);
        assertEq(rewards.claimRewards(late), 0);
        assertEq(token.stakingClaimed(), claimed);

        // Older epochs stay claimable long after the cutoff, and unstaking still works.
        late[0] = 100;
        vm.prank(user);
        expected = originalRewards.claimRewards(late);
        vm.prank(user);
        assertEq(rewards.claimRewards(late), expected);
        assertGt(expected, 0);
        assertEq(token.balanceOf(user), original.balanceOf(user));
        initiateBoth();
        vm.warp(block.timestamp + 30 days);
        completeBoth();
    }

    function testEveryStakingEpochClaimedLeavesOnlyDustUnderFrozenBudget() public {
        upgrade();
        vm.warp(START + 400 * 2 days);
        uint256[] memory epochs = new uint256[](300);
        for (uint256 i; i < epochs.length; ++i) {
            epochs[i] = i;
        }
        vm.prank(user);
        uint256 actual = rewards.claimRewards(epochs);
        uint256 budget = token.getTotalStakingEmissionsAtEpochStart(token.getCurrentEpoch());
        // The only staker earns every epoch in full; per-epoch rounding leaves at most one wei each.
        assertLe(actual, budget);
        assertLe(budget - actual, STAKING_CUTOFF_EPOCH);
        assertEq(token.stakingClaimed(), actual);
    }

    function testEveryEpochThroughTenYearsMatchesFrozenStakingAndPoVW() public {
        upgrade();
        uint256 frozenPoVW = original.getTotalPoVWEmissionsAtEpochStart(CUTOFF_EPOCH);
        uint256 stakingPaid;
        for (uint256 epoch; epoch <= 1820; ++epoch) {
            uint256 emission = stakingEmission(epoch, STAKING_CUTOFF_EPOCH);
            assertEq(token.getStakingEmissionsForEpoch(epoch), emission);
            assertEq(token.getTotalStakingEmissionsAtEpochStart(epoch), stakingTotal(epoch, STAKING_CUTOFF_EPOCH));
            if (epoch < CUTOFF_EPOCH) {
                assertEq(token.getSupplyAtEpochStart(epoch), original.getSupplyAtEpochStart(epoch));
                assertEq(token.getEmissionsForEpoch(epoch), original.getEmissionsForEpoch(epoch));
            } else {
                assertEq(token.getTotalPoVWEmissionsAtEpochStart(epoch), frozenPoVW);
                assertEq(token.getPoVWEmissionsForEpoch(epoch), 0);
                assertEq(token.getEmissionsForEpoch(epoch), emission);
                assertEq(
                    token.getSupplyAtEpochStart(epoch),
                    original.INITIAL_SUPPLY() + frozenPoVW + stakingTotal(epoch, STAKING_CUTOFF_EPOCH)
                );
            }
            // Per-epoch rounding can leave dust relative to the cumulative budget.
            stakingPaid += emission;
            uint256 cumulativeBudget = token.getTotalStakingEmissionsAtEpochStart(epoch + 1);
            assertLe(stakingPaid, cumulativeBudget);
            assertLe(cumulativeBudget - stakingPaid, epoch + 1);
        }
    }
}
