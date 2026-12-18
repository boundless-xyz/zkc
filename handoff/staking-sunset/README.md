# Ethereum ZKC staking sunset

Use the unsigned Transaction Builder file supplied separately with the Foundation review notes. The implementation is deployed. The remaining change is one Safe call to the ZKC proxy. Check the proxy before signing and skip deployment scripts.

The contract sources match [staking sunset PR #46 at a58d8ae](https://github.com/boundless-xyz/zkc/pull/46/commits/a58d8ae304590aaab4d6e2088ec76b0a02fcf8ad). The [mainnet metadata](../../deployment.toml) describes the implementation active before the upgrade. The [deployment defaults](../../script/README.md#upgrades) select [ZKCFreeze](../../src/ZKCFreeze.sol) to preserve the account restriction.

| Ethereum mainnet | Expected value |
| --- | --- |
| [Admin Safe](https://app.safe.global/home?safe=eth:0x3886eEaf95AA2bDDdf0C924925e290291f70447F) | `0x3886eEaf95AA2bDDdf0C924925e290291f70447F` |
| [ZKC proxy](https://etherscan.io/address/0x000006c2A22ff4A44ff1f5d0F2ed65F781F55555) | `0x000006c2A22ff4A44ff1f5d0F2ed65F781F55555` |
| Last paid epoch, 238 | 30 Dec 2026 20:41:35 through 1 Jan 2027 20:41:34 UTC |
| Scheduled emissions | 83,140,992.031818084647157448 ZKC |
| Final scheduled supply | 1,083,140,992.031818084647157448 ZKC |

## Reproduce the checks

Use Foundry with solc 0.8.26 and an Ethereum archive RPC. Run from the repository root. No signing key is needed.

```bash
git submodule update --init
git -C lib/openzeppelin-contracts-upgradeable submodule update --init lib/openzeppelin-contracts
export MAINNET_RPC_URL='<archive RPC URL>'
export FOUNDRY_PROFILE=freeze FOUNDRY_FFI=false
forge test --match-contract '^ZKC(StakingSunsetFork|Sunset)Test$' -vv
```

The [source suite](../../test/zkc/ZKCStakingSunset.Fork.t.sol) builds a fresh implementation on a fork at block 26,565,559. The [deployed suite](../../test/zkc/ZKCSafeImport.Fork.t.sol) repeats the checks at [block 26,659,385](https://etherscan.io/block/26659385) with the actual deployment and Safe v1.4.1. It simulates three owner approvals and checks that two approvals fail.

Copy the original `ethereum-mainnet-zkc-upgrade.json` into this directory. Git ignores it. Take both hashes from the independently reviewed signer notes. Keep the leading `0x` on both values.

```bash
export ZKC_PACKET_SHA256='0x<file-SHA-256>'
export ZKC_RUNTIME_HASH='0x<implementation-runtime-Keccak-256>'
ZKC_TEST_DEPLOYED=true forge test --match-contract '^ZKCSafeImportForkTest$' -vv
```

The deployed suite requires the exact file bytes. It checks the proxy, chain, Safe, method, zero value and empty initializer, then submits the encoded call to the forked Safe. A skipped suite does not verify the deployment. These tests use historical state. Simulate the final transaction again against live state.

## Before and after execution

1. Confirm audit sign-off covers the deployed bytecode. Check the [Safe queue](https://app.safe.global/transactions/queue?safe=eth:0x3886eEaf95AA2bDDdf0C924925e290291f70447F), current owners, threshold and nonce with the Foundation. Using an occupied nonce supersedes the other proposal if the upgrade executes first.
2. Import only the JSON into [Transaction Builder](https://github.com/safe-global/safe-wallet-monorepo/releases/tag/tx-builder-v2.1.0) on chain 1. Check for one direct CALL to the proxy with 0 ETH and `upgradeToAndCall(newImplementation, 0x)`. Compare the implementation and transaction hash with the signer notes for the **actual** nonce and gas fields. Recompute the hash if they differ.
3. Target execution before epoch 239 starts on 1 Jan 2027 at 20:41:35 UTC. The transaction has no expiry. If delayed, review supply and claims again. Under the old code epoch 239 becomes claimable on 3 Jan at 20:41:35 UTC.
4. Verify the proxy implementation slot and zero staking emissions from epoch 239, then update the deployment metadata with the executed implementation and source commit. Reverting to the previous implementation would resume emissions.
