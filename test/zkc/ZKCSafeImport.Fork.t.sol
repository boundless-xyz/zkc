// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ZKCStakingSunsetForkTest} from "./ZKCStakingSunset.Fork.t.sol";
import {ISafe} from "./ZKCFreeze.Fork.t.sol";
import {ZKCFreeze} from "../../src/ZKCFreeze.sol";

interface ISafeVersion {
    function VERSION() external view returns (string memory);
}

/// @dev Replay the staking suite through the live Safe and deployed implementation on a pinned fork.
contract ZKCSafeImportForkTest is ZKCStakingSunsetForkTest {
    ISafe constant safe = ISafe(SAFE);
    string constant PACKET = "handoff/staking-sunset/ethereum-mainnet-zkc-upgrade.json";
    bytes internal callData;

    function setUp() public override {
        if (!vm.envOr("ZKC_TEST_DEPLOYED", false)) {
            vm.skip(true);
            return;
        }
        require(bytes(vm.envString("MAINNET_RPC_URL")).length > 0, "missing MAINNET_RPC_URL");
        // Pin every byte, including the ABI, to the file validated with Transaction Builder.
        string memory json = vm.readFile(PACKET);
        assertEq(sha256(bytes(json)), vm.envBytes32("ZKC_PACKET_SHA256"), "unexpected Safe file");

        _setUpFork(26_659_385, 231);
        assertEq(block.chainid, 1);
        assertEq(ISafeVersion(SAFE).VERSION(), "1.4.1");
        assertEq(safe.getThreshold(), 3);
        assertEq(safe.getOwners().length, 6);
        assertTrue(zkc.hasRole(zkc.ADMIN_ROLE(), SAFE));

        assertEq(vm.parseJsonString(json, ".chainId"), "1");
        assertEq(vm.parseJsonAddress(json, ".meta.createdFromSafeAddress"), SAFE);
        assertFalse(vm.keyExistsJson(json, ".transactions[1]"));
        assertEq(vm.parseJsonAddress(json, ".transactions[0].to"), address(zkc));
        assertEq(vm.parseJsonString(json, ".transactions[0].value"), "0");
        assertEq(vm.parseJsonString(json, ".transactions[0].contractMethod.name"), "upgradeToAndCall");
        impl = ZKCFreeze(vm.parseJsonAddress(json, ".transactions[0].contractInputsValues.newImplementation"));
        bytes memory init = vm.parseJsonBytes(json, ".transactions[0].contractInputsValues.data");
        assertEq(init.length, 0);
        assertEq(address(impl).codehash, vm.envBytes32("ZKC_RUNTIME_HASH"), "unexpected implementation");
        assertEq(impl.proxiableUUID(), IMPL_SLOT);
        callData = abi.encodeCall(zkc.upgradeToAndCall, (address(impl), init));
    }

    function _execute(address to, bytes memory data, uint256 count) internal {
        bytes32 digest = safe.getTransactionHash(to, 0, data, 0, 0, 0, 0, address(0), address(0), safe.nonce());
        bytes memory sigs = _approve(safe, digest, count);
        if (count < safe.getThreshold()) vm.expectRevert(bytes("GS020"));
        bool success = safe.execTransaction(to, 0, data, 0, 0, 0, 0, address(0), payable(address(0)), sigs);
        if (count >= safe.getThreshold()) assertTrue(success);
    }

    function _upgrade() internal override {
        uint256 nonce = safe.nonce();
        uint256 supply = zkc.totalSupply();
        address[] memory owners = safe.getOwners();
        _execute(address(zkc), callData, 3);
        assertEq(safe.nonce(), nonce + 1);
        assertEq(safe.getOwners(), owners);
        assertEq(safe.getThreshold(), 3);
        assertEq(_impl(), address(impl));
        assertEq(zkc.totalSupply(), supply);
        assertEq(zkc.getStakingEmissionsForEpoch(239), 0);
    }

    function test_twoApprovalsRejected() public {
        uint256 nonce = safe.nonce();
        _execute(address(zkc), callData, 2);
        assertEq(safe.nonce(), nonce);
        assertEq(_impl(), LIVE_IMPL);
    }

    function test_importAfterNonceAdvancesInLastPaidEpoch() public {
        // A prior transaction can consume the next nonce before the upgrade is signed.
        uint256 nonce = safe.nonce();
        _execute(SAFE, "", 3);
        assertEq(safe.nonce(), nonce + 1);
        vm.warp(CUTOFF - 1);
        _upgrade();
        vm.warp(CUTOFF);
        assertEq(zkc.totalSupply(), FROZEN_SUPPLY);
    }
}
