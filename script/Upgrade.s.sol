// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {console2} from "forge-std/Script.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {Upgrades, Options} from "openzeppelin-foundry-upgrades/Upgrades.sol";
import {ConfigLoader, DeploymentConfig} from "./Config.s.sol";
import {BaseDeployment} from "./BaseDeployment.s.sol";
import {ZKC} from "../src/ZKC.sol";
import {veZKC} from "../src/veZKC.sol";
import {StakingRewards} from "../src/rewards/StakingRewards.sol";
import {SupplyCalculator} from "../src/calculators/SupplyCalculator.sol";

/**
 * Sample Usage for ZKC upgrade:
 *
 * # Option 1: Safe upgrade with reference build (recommended)
 * # First, create reference build from deployed ZKC commit:
 * export DEPLOYED_COMMIT=$(python3 -c "import tomlkit; print(tomlkit.load(open('deployment.toml'))['deployment']['$CHAIN_KEY']['zkc-commit'])")
 * WORKTREE_PATH="../zkc-reference-${DEPLOYED_COMMIT}"
 * git worktree add "$WORKTREE_PATH" "$DEPLOYED_COMMIT"
 * cd "$WORKTREE_PATH"
 * forge build --profile reference
 * cp -R out-reference/build-info "$OLDPWD/build-info-reference"
 * cd "$OLDPWD"
 *
 * # Then run upgrade:
 * export CHAIN_KEY="anvil"
 * forge script script/Upgrade.s.sol:UpgradeZKC \
 *     --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80 \
 *     --broadcast \
 *     --rpc-url http://127.0.0.1:8545
 *
 * # Option 2: Skip safety checks (WARNING: No reference build needed but unsafe!)
 * export CHAIN_KEY="anvil"
 * export SKIP_SAFETY_CHECKS=true
 * forge script script/Upgrade.s.sol:UpgradeZKC \
 *     --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80 \
 *     --broadcast \
 *     --rpc-url http://127.0.0.1:8545
 *
 * # Mainnet Safe upgrade. The manager selects the metadata-free ZKC staking sunset build.
 * # For direct Forge runs set FOUNDRY_PROFILE=freeze and FOUNDRY_OUT=out-freeze.
 * GNOSIS_EXECUTE=true PRIVATE_KEY=0x... CHAIN_KEY=ethereum-mainnet ./script/manage upgrade-zkc --broadcast
 *
 * # Then confirm the deployed code is the reviewed artifact (only the UUPS __self immutable may differ) and that
 * # it carries no CBOR metadata:
 * IMPL=0x...; diff <(cast code $IMPL -r $RPC | sed "s/${IMPL#0x}/0000000000000000000000000000000000000000/gI") \
 *   <(jq -r .deployedBytecode.object out-freeze/ZKCFreeze.sol/ZKCFreeze.json) && echo "bytecode matches"
 * cast code $IMPL -r $RPC | grep -c a2646970667358   # must print 0
 */
// Base contract with common upgrade logic
abstract contract BaseZKCUpgrade is BaseDeployment {
    // ZKC staking sunset creation bytecode from a58d8ae, built with the freeze profile.
    bytes32 private constant STAKING_SUNSET_INIT_CODE_HASH =
        0x471a48c2c78cac5ff627cc429d160e4a98d0c85aa742b4937a268a6868b42c28;

    /// @notice Deploy implementation and optionally upgrade ZKC contracts
    /// @param proxyAddress The proxy contract address to upgrade
    /// @param initializerData The initializer call data (empty for no initializer)
    /// @return newImpl The new implementation address after deployment/upgrade
    function _deployImplementationAndUpgrade(address proxyAddress, bytes memory initializerData)
        internal
        returns (address newImpl)
    {
        // Check for deployment mode flags
        bool gnosisExecute = vm.envOr("GNOSIS_EXECUTE", false);
        bool skipSafetyChecks = vm.envOr("SKIP_SAFETY_CHECKS", false);
        // Using plain ZKC on mainnet would release the existing account freeze.
        string memory freeze = "ZKCFreeze.sol:ZKCFreeze";
        string memory implContract = vm.envOr("ZKC_IMPL_CONTRACT", block.chainid == 1 ? freeze : "ZKC.sol:ZKC");
        if (Strings.equal(implContract, freeze)) {
            require(
                Strings.equal(vm.envOr("FOUNDRY_PROFILE", string("")), "freeze")
                    && Strings.equal(vm.envOr("FOUNDRY_OUT", string("")), "out-freeze"),
                "The ZKC staking sunset build requires FOUNDRY_PROFILE=freeze FOUNDRY_OUT=out-freeze"
            );
        }
        console2.log("Implementation artifact: ", implContract);

        // Prepare upgrade options
        Options memory opts;

        if (skipSafetyChecks) {
            console2.log("WARNING: Skipping all upgrade safety checks and reference build!");
            opts.unsafeSkipAllChecks = true;
        } else {
            // Get the ZKC commit hash from deployment config for commit-specific reference build
            (DeploymentConfig memory config,) = ConfigLoader.loadDeploymentConfig(vm);
            string memory zkcCommit = config.zkcCommit;
            require(bytes(zkcCommit).length > 0, "ZKC commit hash not found in deployment config");

            // Only set reference contract when doing safety checks
            string memory referenceBuildDir = string.concat("build-info-reference-", zkcCommit);
            opts.referenceContract = string.concat(referenceBuildDir, block.chainid == 1 ? ":ZKCFreeze" : ":ZKC");
            opts.referenceBuildInfoDir = referenceBuildDir;
            console2.log("Using reference build directory: ", referenceBuildDir);

            if (block.chainid == 1 && Strings.equal(implContract, freeze) && initializerData.length == 0) {
                require(_getImplementationAddress(proxyAddress) == config.zkcImpl, "ZKC implementation mismatch");
                require(
                    keccak256(vm.getCode(implContract)) == STAKING_SUNSET_INIT_CODE_HASH,
                    "Unexpected ZKC staking sunset build"
                );
                // This proxy is initialized. The upgrade adds no storage and inherits ZKC's initializer.
                // Validate the parent without exceptions before allowing the inherited initializer on this build.
                Upgrades.validateUpgrade("ZKC.sol:ZKC", opts);
                opts.unsafeAllow = "missing-initializer";
            }
        }

        if (gnosisExecute) {
            console2.log("GNOSIS_EXECUTE=true: Deploying new implementation for Safe upgrade");
            console2.log("Target proxy address: ", proxyAddress);
            address currentImpl = _getImplementationAddress(proxyAddress);
            console2.log("Current implementation: ", currentImpl);

            // Use prepareUpgrade for validation + deployment
            newImpl = Upgrades.prepareUpgrade(implContract, opts);
            console2.log("New implementation deployed: ", newImpl);

            // Print Gnosis Safe transaction info
            _printGnosisSafeInfo(proxyAddress, newImpl, initializerData);
        } else {
            console2.log("Upgrading ZKC at: ", proxyAddress);
            address currentImpl = _getImplementationAddress(proxyAddress);
            console2.log("Current implementation: ", currentImpl);

            // Perform upgrade with optional initializer
            Upgrades.upgradeProxy(proxyAddress, implContract, initializerData, opts);

            newImpl = Upgrades.getImplementationAddress(proxyAddress);
            console2.log("Upgraded ZKC implementation to: ", newImpl);
        }

        return newImpl;
    }
}

contract UpgradeZKC is BaseZKCUpgrade {
    function run() public returns (address newImpl) {
        (DeploymentConfig memory config, string memory deploymentKey) = ConfigLoader.loadDeploymentConfig(vm);
        require(config.zkc != address(0), "ZKC not deployed");

        vm.startBroadcast();

        address currentImpl = _getImplementationAddress(config.zkc);
        newImpl = _deployImplementationAndUpgrade(config.zkc, ""); // No initializer

        vm.stopBroadcast();

        bool gnosisExecute = vm.envOr("GNOSIS_EXECUTE", false);
        // A prepared implementation is not yet the proxy implementation.
        if (!gnosisExecute) {
            _updateDeploymentConfig(deploymentKey, "zkc-impl-prev", currentImpl);
            _updateDeploymentConfig(deploymentKey, "zkc-impl", newImpl);
            _updateZKCCommit(deploymentKey);
        }

        // Print Gnosis Safe transaction info (only if not in GNOSIS_EXECUTE mode)
        if (!gnosisExecute) {
            _printGnosisSafeInfo(config.zkc, newImpl, "");
        }

        // Verify results
        if (gnosisExecute) {
            console2.log("================================================");
            console2.log("ZKC Implementation Deployment Complete");
            console2.log("New Implementation: ", newImpl);
            console2.log("Proxy NOT upgraded - use Gnosis Safe to complete upgrade");
        } else {
            ZKC zkcContract = ZKC(config.zkc);
            console2.log("Proxy still points to ZKC: ", address(zkcContract) == config.zkc);
            console2.log("Implementation updated: ", newImpl != config.zkcImpl);
            console2.log("================================================");
            console2.log("ZKC Upgrade Complete");
            console2.log("New Implementation: ", newImpl);
        }
    }
}

/**
 * Sample Usage for ZKC upgrade with initializeV2:
 *
 * # Option 1: Safe upgrade with reference build (recommended)
 * # First, create reference build from deployed ZKC commit:
 * export DEPLOYED_COMMIT=$(python3 -c "import tomlkit; print(tomlkit.load(open('deployment.toml'))['deployment']['$CHAIN_KEY']['zkc-commit'])")
 * WORKTREE_PATH="../zkc-reference-${DEPLOYED_COMMIT}"
 * git worktree add "$WORKTREE_PATH" "$DEPLOYED_COMMIT"
 * cd "$WORKTREE_PATH"
 * forge build --profile reference
 * cp -R out-reference/build-info "$OLDPWD/build-info-reference"
 * cd "$OLDPWD"
 *
 * # Then run upgrade:
 * export CHAIN_KEY="anvil"
 * forge script script/Upgrade.s.sol:UpgradeZKC_InitV2 \
 *     --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80 \
 *     --broadcast \
 *     --rpc-url http://127.0.0.1:8545
 */
contract UpgradeZKC_InitV2 is BaseZKCUpgrade {
    function run() public {
        (DeploymentConfig memory config, string memory deploymentKey) = ConfigLoader.loadDeploymentConfig(vm);
        require(config.zkc != address(0), "ZKC not deployed");

        vm.startBroadcast();

        address currentImpl = _getImplementationAddress(config.zkc);
        bytes memory initializerData = abi.encodeCall(ZKC.initializeV2, ());
        address newImpl = _deployImplementationAndUpgrade(config.zkc, initializerData);

        vm.stopBroadcast();

        // Update deployment.toml with new implementation and store previous
        _updateDeploymentConfig(deploymentKey, "zkc-impl-prev", currentImpl);
        _updateDeploymentConfig(deploymentKey, "zkc-impl", newImpl);
        _updateZKCCommit(deploymentKey);

        // Print Gnosis Safe transaction info (only if not in GNOSIS_EXECUTE mode)
        bool gnosisExecute = vm.envOr("GNOSIS_EXECUTE", false);
        if (!gnosisExecute) {
            _printGnosisSafeInfo(config.zkc, newImpl, initializerData);
        }

        // Verify results
        if (gnosisExecute) {
            console2.log("================================================");
            console2.log("ZKC Implementation Deployment Complete");
            console2.log("New Implementation: ", newImpl);
            console2.log("Proxy NOT upgraded - use Gnosis Safe to complete upgrade");
            console2.log("Note: initializeV2 will be called when Safe executes upgrade");
        } else {
            ZKC zkcContract = ZKC(config.zkc);
            console2.log("Proxy still points to ZKC: ", address(zkcContract) == config.zkc);
            console2.log("Implementation updated: ", newImpl != config.zkcImpl);
            console2.log("initializeV2 called during upgrade");
            console2.log("================================================");
            console2.log("ZKC Upgrade with InitV2 Complete");
            console2.log("New Implementation: ", newImpl);
        }
    }
}

/**
 * Sample Usage for ZKC Start Epochs (initializeV3 only, no upgrade):
 *
 * export CHAIN_KEY="anvil"
 * forge script script/Upgrade.s.sol:ZKCStartEpochs \
 *     --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80 \
 *     --broadcast \
 *     --rpc-url http://127.0.0.1:8545
 *
 * Note: This script calls initializeV3 to start epochs. Requires admin role.
 */
contract ZKCStartEpochs is BaseDeployment {
    function run() public {
        (DeploymentConfig memory config, string memory deploymentKey) = ConfigLoader.loadDeploymentConfig(vm);
        require(config.zkc != address(0), "ZKC not deployed");

        bool gnosisExecute = vm.envOr("GNOSIS_EXECUTE", false);

        if (gnosisExecute) {
            console2.log("GNOSIS_EXECUTE=true: Preparing initializeV3 calldata for Safe execution");
            console2.log("ZKC Contract: ", config.zkc);

            // Print Gnosis Safe transaction info for initializeV3
            bytes memory initV3CallData = abi.encodeCall(ZKC.initializeV3, ());
            console2.log("================================");
            console2.log("================================");
            console2.log("=== GNOSIS SAFE INITIALIZEV3 INFO ===");
            console2.log("Target Address (To): ", config.zkc);
            console2.log("Function: initializeV3()");
            console2.log("Calldata:");
            console2.logBytes(initV3CallData);
            console2.log("");
            console2.log("Expected Events on Successful Execution:");
            console2.log("1. Custom ZKC events related to epoch initialization");
            console2.log("   - Check ZKC contract for specific events emitted by initializeV3");
            console2.log("====================================");

            console2.log("================================================");
            console2.log("ZKC InitializeV3 Calldata Ready");
            console2.log("Transaction NOT executed - use Gnosis Safe to execute");
        } else {
            vm.startBroadcast();

            ZKC zkcContract = ZKC(config.zkc);

            console2.log("Starting ZKC epochs by calling initializeV3...");
            console2.log("ZKC Contract: ", config.zkc);
            console2.log("Current epoch0StartTime: ", zkcContract.epoch0StartTime());

            // Call initializeV3 to start epochs
            zkcContract.initializeV3();

            vm.stopBroadcast();

            // Print Gnosis Safe transaction info for initializeV3
            bytes memory initV3CallData = abi.encodeCall(ZKC.initializeV3, ());
            console2.log("================================");
            console2.log("================================");
            console2.log("=== GNOSIS SAFE INITIALIZEV3 INFO ===");
            console2.log("Target Address (To): ", config.zkc);
            console2.log("Function: initializeV3()");
            console2.log("Calldata:");
            console2.logBytes(initV3CallData);
            console2.log("");
            console2.log("Expected Events on Successful Execution:");
            console2.log("1. Custom ZKC events related to epoch initialization");
            console2.log("   - Check ZKC contract for specific events emitted by initializeV3");
            console2.log("====================================");

            // Verify epoch start
            uint256 newEpoch0StartTime = zkcContract.epoch0StartTime();
            console2.log("New epoch0StartTime: ", newEpoch0StartTime);
            console2.log("Block timestamp: ", block.timestamp);
            console2.log("Epochs started: ", newEpoch0StartTime != type(uint256).max && newEpoch0StartTime != 0);
            console2.log("================================================");
            console2.log("ZKC Epochs Started Successfully");
            console2.log("Epoch 0 Start Time: ", newEpoch0StartTime);
        }
    }
}

/**
 * Sample Usage for veZKC upgrade:
 *
 * # First, create reference build from deployed veZKC commit:
 * export DEPLOYED_COMMIT=$(python3 -c "import tomlkit; print(tomlkit.load(open('deployment.toml'))['deployment']['$CHAIN_KEY']['vezkc-commit'])")
 * WORKTREE_PATH="../vezkc-reference-${DEPLOYED_COMMIT}"
 * git worktree add "$WORKTREE_PATH" "$DEPLOYED_COMMIT"
 * cd "$WORKTREE_PATH"
 * forge build --profile reference
 * cp -R out-reference/build-info "$OLDPWD/build-info-reference"
 * cd "$OLDPWD"
 *
 * # Then run upgrade:
 * export CHAIN_KEY="anvil"
 * forge script script/Upgrade.s.sol:UpgradeVeZKC \
 *     --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80 \
 *     --broadcast \
 *     --rpc-url http://127.0.0.1:8545
 */
contract UpgradeVeZKC is BaseDeployment {
    function run() public {
        (DeploymentConfig memory config, string memory deploymentKey) = ConfigLoader.loadDeploymentConfig(vm);
        require(config.veZKC != address(0), "veZKC not deployed");

        vm.startBroadcast();

        // Check for skip safety checks flag
        bool skipSafetyChecks = vm.envOr("SKIP_SAFETY_CHECKS", false);

        // Prepare upgrade options with reference contract
        Options memory opts;

        if (skipSafetyChecks) {
            console2.log("WARNING: Skipping all upgrade safety checks and reference build!");
            opts.unsafeSkipAllChecks = true;
        } else {
            // Get the veZKC commit hash from deployment config for commit-specific reference build
            string memory veZKCCommit = config.veZKCCommit;
            require(bytes(veZKCCommit).length > 0, "veZKC commit hash not found in deployment config");

            string memory referenceBuildDir = string.concat("build-info-reference-", veZKCCommit);
            opts.referenceContract = string.concat(referenceBuildDir, ":veZKC");
            opts.referenceBuildInfoDir = referenceBuildDir;
            console2.log("Using reference build directory: ", referenceBuildDir);
        }

        console2.log("Upgrading veZKC at: ", config.veZKC);
        address currentImpl = _getImplementationAddress(config.veZKC);
        console2.log("Current implementation: ", currentImpl);

        // Perform safe upgrade
        Upgrades.upgradeProxy(
            config.veZKC,
            "veZKC.sol:veZKC",
            "", // No reinitializer
            opts
        );

        address newImpl = Upgrades.getImplementationAddress(config.veZKC);
        console2.log("Upgraded veZKC implementation to: ", newImpl);

        vm.stopBroadcast();

        // Update deployment.toml with new implementation and store previous
        _updateDeploymentConfig(deploymentKey, "vezkc-impl-prev", currentImpl);
        _updateDeploymentConfig(deploymentKey, "vezkc-impl", newImpl);
        _updateVeZKCCommit(deploymentKey);

        // Verify upgrade
        veZKC veZKCContract = veZKC(config.veZKC);
        console2.log("Proxy still points to veZKC: ", address(veZKCContract) == config.veZKC);
        console2.log("Implementation updated: ", newImpl != config.veZKCImpl);
        console2.log("ZKC token still configured: ", address(veZKCContract.zkcToken()) == config.zkc);
        console2.log("================================================");
        console2.log("veZKC Upgrade Complete");
        console2.log("New Implementation: ", newImpl);
    }
}

/**
 * Sample Usage for StakingRewards upgrade:
 *
 * # First, create reference build from deployed StakingRewards commit:
 * export DEPLOYED_COMMIT=$(python3 -c "import tomlkit; print(tomlkit.load(open('deployment.toml'))['deployment']['$CHAIN_KEY']['staking-rewards-commit'])")
 * WORKTREE_PATH="../staking-rewards-reference-${DEPLOYED_COMMIT}"
 * git worktree add "$WORKTREE_PATH" "$DEPLOYED_COMMIT"
 * cd "$WORKTREE_PATH"
 * forge build --profile reference
 * cp -R out-reference/build-info "$OLDPWD/build-info-reference"
 * cd "$OLDPWD"
 *
 * # Then run upgrade:
 * export CHAIN_KEY="anvil"
 * forge script script/Upgrade.s.sol:UpgradeStakingRewards \
 *     --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80 \
 *     --broadcast \
 *     --rpc-url http://127.0.0.1:8545
 */
contract UpgradeStakingRewards is BaseDeployment {
    function run() public {
        (DeploymentConfig memory config, string memory deploymentKey) = ConfigLoader.loadDeploymentConfig(vm);
        require(config.stakingRewards != address(0), "StakingRewards not deployed");

        // Check for deployment mode flags
        bool gnosisExecute = vm.envOr("GNOSIS_EXECUTE", false);
        bool skipSafetyChecks = vm.envOr("SKIP_SAFETY_CHECKS", false);

        // Prepare upgrade options with reference contract
        Options memory opts;

        if (skipSafetyChecks) {
            console2.log("WARNING: Skipping all upgrade safety checks and reference build!");
            opts.unsafeSkipAllChecks = true;
        } else {
            // Get the StakingRewards commit hash from deployment config for commit-specific reference build
            string memory stakingRewardsCommit = config.stakingRewardsCommit;
            require(bytes(stakingRewardsCommit).length > 0, "StakingRewards commit hash not found in deployment config");

            string memory referenceBuildDir = string.concat("build-info-reference-", stakingRewardsCommit);
            opts.referenceContract = string.concat(referenceBuildDir, ":StakingRewards");
            opts.referenceBuildInfoDir = referenceBuildDir;
            console2.log("Using reference build directory: ", referenceBuildDir);
        }

        address currentImpl = _getImplementationAddress(config.stakingRewards);
        address newImpl;

        if (gnosisExecute) {
            console2.log("GNOSIS_EXECUTE=true: Deploying new implementation for Safe upgrade");
            console2.log("Target proxy address: ", config.stakingRewards);
            console2.log("Current implementation: ", currentImpl);

            vm.startBroadcast();

            // Use prepareUpgrade for validation + deployment
            newImpl = Upgrades.prepareUpgrade("StakingRewards.sol:StakingRewards", opts);
            console2.log("New implementation deployed: ", newImpl);

            vm.stopBroadcast();

            // Print Gnosis Safe transaction info
            _printGnosisSafeInfo(config.stakingRewards, newImpl, "");
        } else {
            console2.log("Upgrading StakingRewards at: ", config.stakingRewards);
            console2.log("Current implementation: ", currentImpl);

            vm.startBroadcast();

            // Perform safe upgrade
            Upgrades.upgradeProxy(
                config.stakingRewards,
                "StakingRewards.sol:StakingRewards",
                "", // No reinitializer
                opts
            );

            newImpl = Upgrades.getImplementationAddress(config.stakingRewards);
            console2.log("Upgraded StakingRewards implementation to: ", newImpl);

            vm.stopBroadcast();
        }

        // Update deployment.toml with new implementation and store previous
        _updateDeploymentConfig(deploymentKey, "staking-rewards-impl-prev", currentImpl);
        _updateDeploymentConfig(deploymentKey, "staking-rewards-impl", newImpl);
        _updateStakingRewardsCommit(deploymentKey);

        // Verify results
        if (gnosisExecute) {
            console2.log("================================================");
            console2.log("StakingRewards Implementation Deployment Complete");
            console2.log("New Implementation: ", newImpl);
            console2.log("Proxy NOT upgraded - use Gnosis Safe to complete upgrade");
        } else {
            StakingRewards stakingRewardsContract = StakingRewards(config.stakingRewards);
            console2.log(
                "Proxy still points to StakingRewards: ", address(stakingRewardsContract) == config.stakingRewards
            );
            console2.log("Implementation updated: ", newImpl != config.stakingRewardsImpl);
            console2.log("ZKC configured: ", address(stakingRewardsContract.zkc()));
            console2.log("veZKC configured: ", address(stakingRewardsContract.veZKC()));
            console2.log("ZKC token still configured: ", address(stakingRewardsContract.zkc()) == config.zkc);
            console2.log("veZKC still configured: ", address(stakingRewardsContract.veZKC()) == config.veZKC);
            console2.log("================================================");
            console2.log("StakingRewards Upgrade Complete");
            console2.log("New Implementation: ", newImpl);
        }
    }
}

contract UpgradeSupplyCalculator is BaseDeployment {
    function run() public {
        (DeploymentConfig memory config, string memory deploymentKey) = ConfigLoader.loadDeploymentConfig(vm);
        require(config.supplyCalculator != address(0), "SupplyCalculator not deployed");

        vm.startBroadcast();

        // Check for skip safety checks flag
        bool skipSafetyChecks = vm.envOr("SKIP_SAFETY_CHECKS", false);

        // Prepare upgrade options with reference contract
        Options memory opts;

        if (skipSafetyChecks) {
            console2.log("WARNING: Skipping all upgrade safety checks and reference build!");
            opts.unsafeSkipAllChecks = true;
        } else {
            // Get the SupplyCalculator commit hash from deployment config for commit-specific reference build
            string memory supplyCalculatorCommit = config.supplyCalculatorCommit;
            require(
                bytes(supplyCalculatorCommit).length > 0, "SupplyCalculator commit hash not found in deployment config"
            );

            string memory referenceBuildDir = string.concat("build-info-reference-", supplyCalculatorCommit);
            opts.referenceContract = string.concat(referenceBuildDir, ":SupplyCalculator");
            opts.referenceBuildInfoDir = referenceBuildDir;
            console2.log("Using reference build directory: ", referenceBuildDir);
        }

        console2.log("Upgrading SupplyCalculator at: ", config.supplyCalculator);
        address currentImpl = _getImplementationAddress(config.supplyCalculator);
        console2.log("Current implementation: ", currentImpl);

        // Perform safe upgrade
        Upgrades.upgradeProxy(
            config.supplyCalculator,
            "SupplyCalculator.sol:SupplyCalculator",
            "", // No reinitializer
            opts
        );

        address newImpl = Upgrades.getImplementationAddress(config.supplyCalculator);
        console2.log("Upgraded SupplyCalculator implementation to: ", newImpl);

        vm.stopBroadcast();

        // Update deployment.toml with new implementation and store previous
        _updateDeploymentConfig(deploymentKey, "supply-calculator-impl-prev", currentImpl);
        _updateDeploymentConfig(deploymentKey, "supply-calculator-impl", newImpl);
        _updateSupplyCalculatorCommit(deploymentKey);

        // Verify upgrade
        SupplyCalculator supplyCalculatorContract = SupplyCalculator(config.supplyCalculator);
        console2.log(
            "Proxy still points to SupplyCalculator: ", address(supplyCalculatorContract) == config.supplyCalculator
        );
        console2.log("Implementation updated: ", newImpl != config.supplyCalculatorImpl);
        console2.log("ZKC token still configured: ", address(supplyCalculatorContract.zkc()) == config.zkc);
        console2.log("Circulating supply: ", supplyCalculatorContract.circulatingSupply());
        console2.log("Circulating supply (in tokens): ", supplyCalculatorContract.circulatingSupply() / 10 ** 18);
        console2.log("================================================");
        console2.log("SupplyCalculator Upgrade Complete");
        console2.log("New Implementation: ", newImpl);
    }
}

/**
 * Sample Usage for SupplyCalculator upgrade with initializeV2:
 *
 * # Option 1: Safe upgrade with reference build (recommended)
 * # First, create reference build from deployed SupplyCalculator commit:
 * export DEPLOYED_COMMIT=$(python3 -c "import tomlkit; print(tomlkit.load(open('deployment.toml'))['deployment']['$CHAIN_KEY']['supply-calculator-commit'])")
 * WORKTREE_PATH="../supply-calculator-reference-${DEPLOYED_COMMIT}"
 * git worktree add "$WORKTREE_PATH" "$DEPLOYED_COMMIT"
 * cd "$WORKTREE_PATH"
 * forge build --profile reference
 * cp -R out-reference/build-info "$OLDPWD/build-info-reference"
 * cd "$OLDPWD"
 *
 * # Then run upgrade:
 * export CHAIN_KEY="anvil"
 * export INITIAL_LOCKED=500000000000000000000000000  # 500M ZKC in wei
 * forge script script/Upgrade.s.sol:UpgradeSupplyCalculatorInitV2 \
 *     --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80 \
 *     --broadcast \
 *     --rpc-url http://127.0.0.1:8545
 */
contract UpgradeSupplyCalculatorInitV2 is BaseDeployment {
    function run() public {
        (DeploymentConfig memory config, string memory deploymentKey) = ConfigLoader.loadDeploymentConfig(vm);
        require(config.supplyCalculator != address(0), "SupplyCalculator not deployed");

        // Read initial locked value from environment variable
        uint256 initialLocked = vm.envUint("INITIAL_LOCKED");
        console2.log("Initial locked value: ", initialLocked);
        console2.log("Initial locked (in tokens): ", initialLocked / 10 ** 18);

        vm.startBroadcast();

        // Check for skip safety checks flag
        bool skipSafetyChecks = vm.envOr("SKIP_SAFETY_CHECKS", false);

        // Prepare upgrade options with reference contract
        Options memory opts;

        if (skipSafetyChecks) {
            console2.log("WARNING: Skipping all upgrade safety checks and reference build!");
            opts.unsafeSkipAllChecks = true;
        } else {
            // Get the SupplyCalculator commit hash from deployment config for commit-specific reference build
            string memory supplyCalculatorCommit = config.supplyCalculatorCommit;
            require(
                bytes(supplyCalculatorCommit).length > 0, "SupplyCalculator commit hash not found in deployment config"
            );

            string memory referenceBuildDir = string.concat("build-info-reference-", supplyCalculatorCommit);
            opts.referenceContract = string.concat(referenceBuildDir, ":SupplyCalculator");
            opts.referenceBuildInfoDir = referenceBuildDir;
            console2.log("Using reference build directory: ", referenceBuildDir);
        }

        address currentImpl = _getImplementationAddress(config.supplyCalculator);
        bytes memory initializerData = abi.encodeCall(SupplyCalculator.initializeV2, (initialLocked));
        address newImpl;

        // Check for deployment mode flags
        bool gnosisExecute = vm.envOr("GNOSIS_EXECUTE", false);

        if (gnosisExecute) {
            console2.log("GNOSIS_EXECUTE=true: Deploying new implementation for Safe upgrade");
            console2.log("Target proxy address: ", config.supplyCalculator);
            console2.log("Current implementation: ", currentImpl);

            // Use prepareUpgrade for validation + deployment
            newImpl = Upgrades.prepareUpgrade("SupplyCalculator.sol:SupplyCalculator", opts);
            console2.log("New implementation deployed: ", newImpl);

            // Print Gnosis Safe transaction info
            _printGnosisSafeInfo(config.supplyCalculator, newImpl, initializerData);
        } else {
            console2.log("Upgrading SupplyCalculator at: ", config.supplyCalculator);
            console2.log("Current implementation: ", currentImpl);

            // Perform upgrade with initializeV2 initializer
            Upgrades.upgradeProxy(
                config.supplyCalculator, "SupplyCalculator.sol:SupplyCalculator", initializerData, opts
            );

            newImpl = Upgrades.getImplementationAddress(config.supplyCalculator);
            console2.log("Upgraded SupplyCalculator implementation to: ", newImpl);
        }

        vm.stopBroadcast();

        // Update deployment.toml with new implementation and store previous
        _updateDeploymentConfig(deploymentKey, "supply-calculator-impl-prev", currentImpl);
        _updateDeploymentConfig(deploymentKey, "supply-calculator-impl", newImpl);
        _updateSupplyCalculatorCommit(deploymentKey);

        // Print Gnosis Safe transaction info (only if not in GNOSIS_EXECUTE mode)
        if (!gnosisExecute) {
            _printGnosisSafeInfo(config.supplyCalculator, newImpl, initializerData);
        }

        // Verify results
        if (gnosisExecute) {
            console2.log("================================================");
            console2.log("SupplyCalculator Implementation Deployment Complete");
            console2.log("New Implementation: ", newImpl);
            console2.log("Proxy NOT upgraded - use Gnosis Safe to complete upgrade");
            console2.log("Note: initializeV2 will be called when Safe executes upgrade");
        } else {
            SupplyCalculator supplyCalculatorContract = SupplyCalculator(config.supplyCalculator);
            console2.log(
                "Proxy still points to SupplyCalculator: ", address(supplyCalculatorContract) == config.supplyCalculator
            );
            console2.log("Implementation updated: ", newImpl != config.supplyCalculatorImpl);
            console2.log("ZKC token still configured: ", address(supplyCalculatorContract.zkc()) == config.zkc);
            console2.log("Claimed total supply: ", supplyCalculatorContract.zkc().claimedTotalSupply());
            console2.log(
                "Claimed total supply (in tokens): ", supplyCalculatorContract.zkc().claimedTotalSupply() / 10 ** 18
            );
            console2.log("Locked value: ", supplyCalculatorContract.locked());
            console2.log("Locked value (in tokens): ", supplyCalculatorContract.locked() / 10 ** 18);
            console2.log("Unlocked value: ", supplyCalculatorContract.unlocked());
            console2.log("Unlocked value (in tokens): ", supplyCalculatorContract.unlocked() / 10 ** 18);
            console2.log("Circulating supply: ", supplyCalculatorContract.circulatingSupply());
            console2.log("Circulating supply (in tokens): ", supplyCalculatorContract.circulatingSupply() / 10 ** 18);
            console2.log("initializeV2 called during upgrade");
            console2.log("================================================");
            console2.log("SupplyCalculator Upgrade with InitV2 Complete");
            console2.log("New Implementation: ", newImpl);
        }
    }
}
