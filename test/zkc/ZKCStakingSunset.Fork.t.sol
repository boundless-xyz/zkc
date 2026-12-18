// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Test.sol";
import {ZKC} from "../../src/ZKC.sol";
import {ZKCFreeze} from "../../src/ZKCFreeze.sol";
import {veZKC} from "../../src/veZKC.sol";
import {StakingRewards} from "../../src/rewards/StakingRewards.sol";
import {SupplyCalculator} from "../../src/calculators/SupplyCalculator.sol";
import {ISafe} from "./ZKCFreeze.Fork.t.sol";

/// @notice Mainnet fork test for the staking emissions cutoff, upgrading from the live ZKCFreeze implementation.
/// @dev Run with: MAINNET_RPC_URL=<url> FOUNDRY_PROFILE=freeze forge test --match-contract ZKCStakingSunsetForkTest
contract ZKCStakingSunsetForkTest is Test {
    ZKC constant zkc = ZKC(0x000006c2A22ff4A44ff1f5d0F2ed65F781F55555);
    veZKC constant vezkc = veZKC(0xE8Ae8eE8ffa57F6a79B6Cbe06BAFc0b05F3ffbf4);
    StakingRewards constant rewards = StakingRewards(0x459d87D54808faC136dDCF439fcc1D8a238311C7);
    SupplyCalculator constant calculator = SupplyCalculator(0x15eB8cA378E33381c867573EF2f25Ca1010f866d);
    address constant SAFE = 0x3886eEaf95AA2bDDdf0C924925e290291f70447F;
    address constant LIVE_IMPL = 0x5c13832f8833D50d4fCc3a1f985226525A44021C;
    /// @dev Staker with an active 424,611 ZKC position and no withdrawal in progress at FORK_BLOCK.
    address constant STAKER = 0xA5Fc702426f9E549d1BDeD365F2Ed07deF4560E2;
    bytes32 constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    uint256 constant FORK_BLOCK = 26565559; // 2026-12-05, epoch 225
    uint256 constant EPOCH0 = 1757536895;
    uint256 constant CUTOFF_EPOCH = 239;
    uint256 constant FROZEN_STAKING_TOTAL = 22828240906698668139429451;
    uint256 constant FROZEN_SUPPLY = 1083140992031818084647157448;

    uint256 constant LAST_START = 1_798_663_295; // 2026-12-30 20:41:35 UTC
    uint256 constant CUTOFF = 1_798_836_095; // 2027-01-01 20:41:35 UTC

    ZKCFreeze impl;
    uint256 internal forkEpoch;

    function setUp() public virtual {
        _setUpFork(FORK_BLOCK, 225);
        impl = new ZKCFreeze();
    }

    function _setUpFork(uint256 forkBlock, uint256 epoch) internal {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc, forkBlock);
        assertEq(_impl(), LIVE_IMPL, "unexpected current ZKC impl");
        assertEq(zkc.epoch0StartTime(), EPOCH0);
        forkEpoch = epoch;
        assertEq(zkc.getCurrentEpoch(), forkEpoch);
        (uint256 staked, uint256 withdrawableAt) = vezkc.getStakedAmountAndWithdrawalTime(STAKER);
        assertGt(staked, 0, "staker has no position");
        assertEq(withdrawableAt, 0, "staker is already unstaking");
    }

    function _upgrade() internal virtual {
        vm.prank(SAFE);
        zkc.upgradeToAndCall(address(impl), "");
        assertEq(_impl(), address(impl));
    }

    function _epochStart(uint256 epoch) internal pure returns (uint256) {
        return EPOCH0 + epoch * 2 days;
    }

    function _range(uint256 from, uint256 to) internal pure returns (uint256[] memory epochs) {
        epochs = new uint256[](to - from + 1);
        for (uint256 i; i < epochs.length; ++i) {
            epochs[i] = from + i;
        }
    }

    function test_upgradeChangesNothingBeforeTheCutoff() public {
        uint256[] memory epochs = _range(0, 238);
        uint256[] memory emissions = new uint256[](epochs.length);
        uint256[] memory totals = new uint256[](epochs.length + 1);
        for (uint256 i; i < epochs.length; ++i) {
            emissions[i] = zkc.getStakingEmissionsForEpoch(i);
            totals[i] = zkc.getTotalStakingEmissionsAtEpochStart(i);
        }
        totals[239] = zkc.getTotalStakingEmissionsAtEpochStart(239);
        uint256 supply = zkc.totalSupply();
        uint256 claimedSupply = zkc.claimedTotalSupply();
        uint256 stakingClaimed = zkc.stakingClaimed();
        uint256 poVWClaimed = zkc.poVWClaimed();
        uint256 circulating = calculator.circulatingSupply();
        uint256 pending = rewards.getPendingRewards(STAKER);
        uint256[] memory owed = rewards.calculateUnclaimedRewards(STAKER, _range(200, 224));

        _upgrade();

        for (uint256 i; i < epochs.length; ++i) {
            assertEq(zkc.getStakingEmissionsForEpoch(i), emissions[i]);
            assertEq(zkc.getTotalStakingEmissionsAtEpochStart(i), totals[i]);
        }
        assertEq(zkc.getTotalStakingEmissionsAtEpochStart(239), totals[239]);
        assertEq(zkc.totalSupply(), supply);
        assertEq(zkc.claimedTotalSupply(), claimedSupply);
        assertEq(zkc.stakingClaimed(), stakingClaimed);
        assertEq(zkc.poVWClaimed(), poVWClaimed);
        assertEq(calculator.circulatingSupply(), circulating);
        assertEq(rewards.getPendingRewards(STAKER), pending);
        assertGt(pending, 0);
        assertEq(rewards.calculateUnclaimedRewards(STAKER, _range(200, 224)), owed);
        assertEq(zkc.SUNSET_TIMESTAMP(), 1793836800);
        assertEq(ZKCFreeze(address(zkc)).FROZEN(), 0xA97bF7836F8A08F9Ed91D41453D371493FAE8d10);
        assertTrue(zkc.hasRole(zkc.ADMIN_ROLE(), SAFE));
        assertTrue(zkc.hasRole(zkc.STAKING_MINTER_ROLE(), address(rewards)));
    }

    function test_lastPaidEpochIs238() public {
        _upgrade();
        assertEq(zkc.getEpochStartTime(238), LAST_START);
        assertEq(zkc.getEpochEndTime(238), CUTOFF - 1);
        assertEq(zkc.getEpochStartTime(239), CUTOFF);

        vm.warp(LAST_START);
        assertEq(zkc.getCurrentEpoch(), 238);
        assertGt(zkc.getStakingEmissionsForEpoch(238), 0);
        vm.warp(CUTOFF - 1);
        assertEq(zkc.getCurrentEpoch(), 238);
        vm.warp(CUTOFF);
        assertEq(zkc.getCurrentEpoch(), 239);
        assertEq(zkc.getStakingEmissionsForEpoch(239), 0);
        assertEq(zkc.getEmissionsForEpoch(239), 0);
    }

    function test_finalScheduledEmissionsAndSupply() public {
        _upgrade();
        uint256 povw = zkc.getTotalPoVWEmissionsAtEpochStart(239);
        uint256 staking = zkc.getTotalStakingEmissionsAtEpochStart(239);
        assertEq(povw, 60_312_751.125119416507727997 ether);
        assertEq(staking, 22_828_240.906698668139429451 ether);
        uint256 scheduled = povw + staking;
        assertEq(scheduled, 83_140_992.031818084647157448 ether);
        assertEq(zkc.INITIAL_SUPPLY(), 1_000_000_000 ether);
        uint256 supply = zkc.INITIAL_SUPPLY() + scheduled;

        vm.warp(CUTOFF - 1);
        assertLt(zkc.totalSupply(), supply);
        vm.warp(CUTOFF);
        assertEq(zkc.totalSupply(), supply);
        assertEq(calculator.totalSupplyAmountRounded(), 1_083_140_992);
        assertEq(calculator.totalSupplyAmountRounded() - zkc.INITIAL_SUPPLY() / 1e18, 83_140_992);

        // The old schedule reaches the same total at epoch 239 but keeps growing afterwards.
        assertEq(zkc.getSupplyAtEpochStart(240), supply);
        vm.warp(CUTOFF + 3650 days);
        assertEq(zkc.totalSupply(), supply);
        assertEq(calculator.totalSupply(), supply);
        assertEq(zkc.getEmissionsForEpoch(zkc.getCurrentEpoch()), 0);
    }

    function test_scheduleIsFrozenFromEpoch239() public {
        _upgrade();
        assertEq(zkc.STAKING_SUNSET_TIMESTAMP(), 1798848000);
        assertEq(zkc.getStakingEmissionsForEpoch(238), 94386436933005554807692);
        assertEq(zkc.getStakingEmissionsForEpoch(239), 0);
        assertEq(zkc.getStakingEmissionsForEpoch(300), 0);
        assertEq(zkc.getTotalStakingEmissionsAtEpochStart(239), FROZEN_STAKING_TOTAL);
        assertEq(zkc.getTotalStakingEmissionsAtEpochStart(300), FROZEN_STAKING_TOTAL);
        assertEq(zkc.getSupplyAtEpochStart(239), FROZEN_SUPPLY);
        assertEq(zkc.getSupplyAtEpochStart(300), FROZEN_SUPPLY);

        vm.warp(_epochStart(239) - 1);
        assertLt(zkc.totalSupply(), FROZEN_SUPPLY);
        vm.warp(_epochStart(239));
        assertEq(zkc.totalSupply(), FROZEN_SUPPLY);
        vm.warp(_epochStart(1000));
        assertEq(zkc.totalSupply(), FROZEN_SUPPLY);
        assertEq(calculator.totalSupply(), FROZEN_SUPPLY);
        assertEq(calculator.totalSupplyAtTimestamp(block.timestamp), FROZEN_SUPPLY);
        assertEq(rewards.getPendingRewards(STAKER), 0);
    }

    /// @dev Compares the same staker's claims under the live implementation and the new one.
    function test_stakerIsPaidThroughEpoch238Only() public {
        uint256 id = vm.snapshotState();
        vm.warp(_epochStart(241));
        vm.startPrank(STAKER);
        uint256 expected = rewards.claimRewards(_range(forkEpoch, 238));
        // Under the live implementation these two epochs would still pay.
        assertGt(rewards.claimRewards(_range(239, 240)), 0);
        vm.stopPrank();
        assertGt(expected, 0);
        vm.revertToState(id);

        _upgrade();
        vm.warp(_epochStart(241));
        uint256 balance = zkc.balanceOf(STAKER);
        uint256 claimed = zkc.stakingClaimed();

        vm.startPrank(STAKER);
        assertEq(rewards.claimRewards(_range(forkEpoch, 240)), expected);
        assertEq(zkc.balanceOf(STAKER), balance + expected);
        assertEq(zkc.stakingClaimed(), claimed + expected);
        assertTrue(rewards.hasUserClaimedRewards(STAKER, 239));
        vm.stopPrank();
    }

    function test_stakerExitsAfterTheCutoff() public {
        _upgrade();
        vm.warp(_epochStart(242));
        uint256 balance = zkc.balanceOf(STAKER);
        (uint256 staked,) = vezkc.getStakedAmountAndWithdrawalTime(STAKER);
        vm.startPrank(STAKER);
        assertEq(rewards.claimRewards(_range(239, 241)), 0);
        assertEq(zkc.balanceOf(STAKER), balance);
        vezkc.initiateUnstake();
        vm.warp(block.timestamp + 30 days);
        vezkc.completeUnstake();
        // Epochs earned before the cutoff remain claimable after the position is closed.
        uint256 late = rewards.claimRewards(_range(forkEpoch, 238));
        vm.stopPrank();
        assertGt(late, 0);
        assertEq(zkc.balanceOf(STAKER), balance + staked + late);
        assertLe(zkc.stakingClaimed(), FROZEN_STAKING_TOTAL);
    }

    function test_freezeStillHolds() public {
        _upgrade();
        address frozen = impl.FROZEN();
        deal(address(zkc), frozen, 1e18);
        vm.prank(frozen);
        vm.expectRevert(abi.encodeWithSelector(ZKCFreeze.AccountFrozen.selector, frozen));
        zkc.transfer(address(1), 1);
    }

    function test_rollbackToLiveImplementationResumesEmissions() public {
        _upgrade();
        vm.prank(SAFE);
        zkc.upgradeToAndCall(LIVE_IMPL, "");
        assertEq(_impl(), LIVE_IMPL);
        assertEq(zkc.getStakingEmissionsForEpoch(239), 94419101742785847252253);
    }

    /// @dev The exact Safe transaction: 3 owners approve and execute upgradeToAndCall(impl, 0x).
    function test_safeExecTransaction() public {
        ISafe safe = ISafe(SAFE);
        assertEq(safe.getThreshold(), 3);
        uint256 nonce = safe.nonce();
        bytes memory data = abi.encodeWithSignature("upgradeToAndCall(address,bytes)", address(impl), "");
        bytes32 txHash = safe.getTransactionHash(address(zkc), 0, data, 0, 0, 0, 0, address(0), address(0), nonce);

        bytes memory sigs = _approve(safe, txHash, 3);
        assertTrue(safe.execTransaction(address(zkc), 0, data, 0, 0, 0, 0, address(0), payable(address(0)), sigs));

        assertEq(safe.nonce(), nonce + 1);
        assertEq(_impl(), address(impl));
        assertEq(zkc.getSupplyAtEpochStart(300), FROZEN_SUPPLY);
    }

    function _approve(ISafe safe, bytes32 txHash, uint256 count) internal returns (bytes memory sigs) {
        address[] memory signers = _sortedFirst(safe.getOwners(), count);
        for (uint256 i; i < signers.length; ++i) {
            vm.prank(signers[i]);
            safe.approveHash(txHash);
            sigs = abi.encodePacked(sigs, bytes32(uint256(uint160(signers[i]))), bytes32(0), uint8(1));
        }
    }

    function _sortedFirst(address[] memory a, uint256 n) internal pure returns (address[] memory out) {
        for (uint256 i; i < a.length; ++i) {
            for (uint256 j = i + 1; j < a.length; ++j) {
                if (a[j] < a[i]) (a[i], a[j]) = (a[j], a[i]);
            }
        }
        out = new address[](n);
        for (uint256 i; i < n; ++i) {
            out[i] = a[i];
        }
    }

    function _impl() internal view returns (address) {
        return address(uint160(uint256(vm.load(address(zkc), IMPL_SLOT))));
    }
}
