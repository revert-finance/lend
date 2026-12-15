// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import "forge-std/Script.sol";
import "../src/poolside/PoolsideFactory.sol";

/// @notice Deploy a replacement PoolsideFactory bound to the custody-fixed Base Aero V3Utils
/// (base-aero-2026-11-26.json) against the live 2026-11-05 Base Aero suite.
/// AutoExit is owned by the Revert Base Safe, so authorization is completed in a follow-up Safe tx.
contract DeployPoolsideFactory is Script {
    // Custody-fixed Base Aero V3Utils (docs/deployments/base-aero-2026-11-26.json, block 62637528).
    V3Utils internal constant UTILS = V3Utils(payable(0x82e55aaD6920E3FB97441772A4D3a22e332D6137));
    // Live 2026-11-05 Base Aero suite (docs/deployments/base-aero-2026-11-05.json).
    V3Vault internal constant VAULT = V3Vault(0x4A315e98D87c049B92e31A677a4DeC63f4eF8F7f);
    AutoRangeAndCompound internal constant AUTOMATION =
        AutoRangeAndCompound(payable(0x3EC2e05000c0cF305AB5664391f888e92f12A23A));
    AutoExit internal constant EXIT = AutoExit(payable(0x14Af659621Ea6B882b966cE07010DaDA722309Cf));
    address internal constant SAFE = 0x45B220860A39f717Dc7daFF4fc08B69CB89d1cc9;
    // Existing factory stays authorized on AutoExit so live holders created by it remain exitable.
    address internal constant PREVIOUS_FACTORY = 0xA0389a0943E602832F1c2b8a33A3C5672eEf5ea6;

    function run() external returns (PoolsideFactory deployed) {
        address deployer = vm.envAddress("AERO_DEPLOYER");
        require(block.chainid == 8453, "Base only");
        require(UTILS.vaults(address(VAULT)), "V3Utils must recognize V3Vault");
        require(AUTOMATION.simpleRewardX64() == uint64((uint256(1) << 64) / 10), "Simple fee must be 10%");
        require(EXIT.operators(PREVIOUS_FACTORY), "Previous PoolsideFactory must remain authorized");

        address exitOwner = EXIT.owner();
        require(exitOwner == SAFE || exitOwner == deployer, "Unexpected AutoExit owner");

        vm.startBroadcast(deployer);
        deployed = new PoolsideFactory(UTILS, VAULT, AUTOMATION, EXIT);
        if (exitOwner == deployer) {
            EXIT.setOperator(address(deployed), true);
        }
        vm.stopBroadcast();

        require(address(deployed.utils()) == address(UTILS), "utils mismatch");
        require(address(deployed.vault()) == address(VAULT), "vault mismatch");
        require(address(deployed.automation()) == address(AUTOMATION), "automation mismatch");
        require(address(deployed.autoExit()) == address(EXIT), "autoExit mismatch");

        bool authorized = EXIT.operators(address(deployed));
        console2.log("POOLSIDE_FACTORY", address(deployed));
        console2.log("V3_UTILS", address(UTILS));
        console2.log("V3_VAULT", address(VAULT));
        console2.log("AUTO_RANGE_AND_COMPOUND", address(AUTOMATION));
        console2.log("AUTO_EXIT", address(EXIT));
        console2.log("AUTO_EXIT_OWNER", exitOwner);
        console2.log("FACTORY_AUTHORIZED", authorized);
        if (!authorized) {
            console2.log("NEXT_SAFE_TARGET", address(EXIT));
            console2.logBytes(abi.encodeCall(EXIT.setOperator, (address(deployed), true)));
        }
    }
}
