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
    address constant DEPLOYED_IMPL = 0x7Da6A9A15b9a8945E00934a7dfFA8037514B1FD8;
    bytes32 constant RUNTIME_HASH = 0x765eb58a0cd4cc3753595e73f2c3cde38a2661d881cb61caf8c15769388ff0cf;
    string constant PACKET = "handoff/staking-sunset/ethereum-mainnet-zkc-upgrade.json";
    bytes internal callData;

    function setUp() public override {
        if (vm.envExists("ZKC_PACKET_SHA256")) {
            require(bytes(vm.envString("MAINNET_RPC_URL")).length > 0, "missing MAINNET_RPC_URL");
            _checkPacket();
        }

        _setUpFork(26_659_385, 231);
        assertEq(block.chainid, 1);
        assertEq(ISafeVersion(SAFE).VERSION(), "1.4.1");
        assertEq(safe.getThreshold(), 3);
        assertEq(safe.getOwners().length, 6);
        assertTrue(zkc.hasRole(zkc.ADMIN_ROLE(), SAFE));

        impl = ZKCFreeze(DEPLOYED_IMPL);
        assertEq(DEPLOYED_IMPL.codehash, RUNTIME_HASH, "unexpected implementation");
        assertEq(impl.proxiableUUID(), IMPL_SLOT);
        callData = abi.encodeCall(zkc.upgradeToAndCall, (DEPLOYED_IMPL, ""));
    }

    function _checkPacket() internal view {
        // The private file must match both the reviewed bytes and the public fork call.
        string memory json = vm.readFile(PACKET);
        assertEq(sha256(bytes(json)), vm.envBytes32("ZKC_PACKET_SHA256"), "unexpected Safe file");
        assertEq(vm.parseJsonString(json, ".chainId"), "1");
        assertEq(vm.parseJsonAddress(json, ".meta.createdFromSafeAddress"), SAFE);
        assertFalse(vm.keyExistsJson(json, ".transactions[1]"));
        assertEq(vm.parseJsonAddress(json, ".transactions[0].to"), address(zkc));
        assertEq(vm.parseJsonString(json, ".transactions[0].value"), "0");
        assertEq(vm.parseJsonString(json, ".transactions[0].contractMethod.name"), "upgradeToAndCall");
        assertEq(vm.parseJsonAddress(json, ".transactions[0].contractInputsValues.newImplementation"), DEPLOYED_IMPL);
        assertEq(vm.parseJsonBytes(json, ".transactions[0].contractInputsValues.data").length, 0);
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

    function test_upgradeAfterNonceAdvancesInLastPaidEpoch() public {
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
