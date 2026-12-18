# Ethereum ZKC staking sunset

[ZKCFreeze](https://etherscan.io/address/0x7Da6A9A15b9a8945E00934a7dfFA8037514B1FD8) was deployed at `0x7Da6A9A15b9a8945E00934a7dfFA8037514B1FD8` in Ethereum block 26,659,075. The [deployment receipt](https://etherscan.io/tx/0x8cd1ab5da2870cd599d627dd028b18d8a7606217ac513513456cb52bd8ae485b) records contract creation. Upgrading the proxy requires a separate Safe call.

The deployed runtime bytecode has Keccak-256 hash `0x765eb58a0cd4cc3753595e73f2c3cde38a2661d881cb61caf8c15769388ff0cf`.

The contract sources match [staking sunset PR #46 at a58d8ae](https://github.com/boundless-xyz/zkc/pull/46/commits/a58d8ae304590aaab4d6e2088ec76b0a02fcf8ad). The [mainnet metadata](../../deployment.toml) describes the implementation active before the upgrade. The [deployment defaults](../../script/README.md#upgrades) select [ZKCFreeze](../../src/ZKCFreeze.sol) to preserve the account restriction.

| Ethereum mainnet | Expected value |
| --- | --- |
| [Admin Safe](https://app.safe.global/home?safe=eth:0x3886eEaf95AA2bDDdf0C924925e290291f70447F) | `0x3886eEaf95AA2bDDdf0C924925e290291f70447F` |
| [ZKC proxy](https://etherscan.io/address/0x000006c2A22ff4A44ff1f5d0F2ed65F781F55555) | `0x000006c2A22ff4A44ff1f5d0F2ed65F781F55555` |
| Last paid epoch, 238 | 30 Dec 2026 20:41:35 through 1 Jan 2027 20:41:34 UTC |
| Scheduled emissions | 83,140,992.031818084647157448 ZKC |
| Final scheduled supply | 1,083,140,992.031818084647157448 ZKC |

## Test the deployed implementation

Run from the repository root with Foundry, solc 0.8.26 and an Ethereum archive RPC. The public tests need no signing key or Foundation file.

```bash
git submodule update --init
git -C lib/openzeppelin-contracts-upgradeable submodule update --init lib/openzeppelin-contracts
export MAINNET_RPC_URL='<archive RPC URL>'
export FOUNDRY_PROFILE=freeze FOUNDRY_FFI=false
forge test --match-contract '^ZKCSafeImportForkTest$' -vv
```

The [deployed suite](../../test/zkc/ZKCSafeImport.Fork.t.sol) checks the runtime hash and UUPS implementation slot at [block 26,659,385](https://etherscan.io/block/26659385). It calls the forked Safe v1.4.1 with simulated owner approvals and checks that two approvals fail and three succeed. It verifies the final supply, staking cutoff, claims, withdrawals and account freeze. Check that the tests ran without skips.

To also run the [source suite](../../test/zkc/ZKCStakingSunset.Fork.t.sol) with a fresh build at block 26,565,559 and the [unit tests](../../test/zkc/ZKC.Sunset.t.sol), use this command.

```bash
forge test --match-contract '^ZKC(StakingSunsetFork|Sunset)Test$' -vv
```

## Optional Foundation file check

Copy the separately supplied `ethereum-mainnet-zkc-upgrade.json` into this directory. Git ignores it. Use the SHA-256 from the independent signer notes, prefixed with `0x`. With the same RPC and Foundry settings, enable the check for one run.

```bash
ZKC_PACKET_SHA256='0x<file-SHA-256>' forge test --match-contract '^ZKCSafeImportForkTest$' -vv
```

This checks the exact file bytes, chain, Safe, single proxy call, zero value, method, implementation and empty initializer against the public test. Simulate the final transaction again against live state before signing.

## Before and after execution

1. Confirm audit sign-off covers the deployed bytecode. Check the [Safe queue](https://app.safe.global/transactions/queue?safe=eth:0x3886eEaf95AA2bDDdf0C924925e290291f70447F), current owners, threshold and nonce with the Foundation. Using an occupied nonce supersedes the other proposal if the upgrade executes first.
2. Import only the JSON into [Transaction Builder](https://github.com/safe-global/safe-wallet-monorepo/releases/tag/tx-builder-v2.1.0) on chain 1. Check for one direct CALL to the proxy with 0 ETH and `upgradeToAndCall(newImplementation, 0x)`. Compare the implementation and transaction hash with the signer notes for the **actual** nonce and gas fields. Recompute the hash if they differ.
3. Target execution before epoch 239 starts on 1 Jan 2027 at 20:41:35 UTC. The transaction has no expiry. If delayed, review supply and claims again. Under the old code epoch 239 becomes claimable on 3 Jan at 20:41:35 UTC.
4. Verify the proxy implementation slot and zero staking emissions from epoch 239, then update the deployment metadata with the executed implementation and source commit. Reverting to the previous implementation would resume emissions.
