// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "aero-lend/V3Vault.sol";
import "aero-lend/InterestRateModel.sol";
import "aero-lend/GaugeManager.sol";
import "aero-lend/transformers/V3Utils.sol";
import "aero-lend/transformers/AutoRangeAndCompound.sol";
import "aero-lend/automators/AutoExit.sol";
import "aero-lend/poolside/PoolsideFactory.sol";
import "aero-lend/poolside/PoolsidePosition.sol";
import "./AeroPeripheryMocks.sol";

/// @notice Fee-on-transfer ERC20 mock to verify `PoolsideFactory._fund` rejects FoT tokens.
contract FeeOnTransferERC20 is PeriphERC20 {
    constructor() PeriphERC20("FeeToken", "FOT") {}

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        uint256 fee = amount / 100;
        uint256 net = amount - fee;
        _spendAllowance(from, msg.sender, amount);
        _transfer(from, to, net);
        if (fee != 0) _burn(from, fee);
        return true;
    }
}

/// @notice Smart-contract beneficiary that intentionally REJECTS raw native ETH (`receive()` reverts),
///         verifying `PoolsidePosition._claimNative()` wraps leftover ETH into WETH cleanly!
contract RejectEthBeneficiary {
    receive() external payable {
        revert("NO_RAW_ETH");
    }

    function createPosition(
        PoolsideFactory factory,
        V3Utils.SwapAndMintParams calldata params,
        AutoExit.PositionConfig calldata exitCfg,
        bool stake
    ) external payable returns (uint256 tid, PoolsidePosition holder) {
        return factory.create{value: msg.value}(params, exitCfg, stake);
    }
}

/// @notice Targeted verification of deep `PoolsideFactory` & `PoolsidePosition` properties proved in
///         `AeroLend/PoolsideDeepProofs.lean`:
///           1. Native ETH funding conservation & WETH-refund safety for ETH-rejecting contract beneficiaries.
///           2. Fee-on-transfer token rejection in `PoolsideFactory._fund`.
///           3. Unconditional manual escape hatch when `autoExitEnabled = false` AND inside gauge penalty window,
///              while automated `executeExit` is blocked by both guards.
///           4. `_settleBalances` overlap idempotence (`token0 == weth` + `weth` slot) & failed quote fallback.
contract PoolsideDeepDiffTest is Test {
    PeriphERC20 internal usdc;
    PeriphERC20 internal weth;
    PeriphERC20 internal aero;
    PeriphFactory internal factory;
    PeriphPool internal mainPool;
    PeriphPool internal aeroUsdcPool;
    PeriphPool internal aeroWethPool;
    PeriphUniversalRouter internal router;
    PeriphNPM internal npm;
    PeriphAeroRootSystem internal rootSys;
    PeriphAeroGaugeFactory internal gFactory;
    PeriphAeroGauge internal gauge;
    PeriphMockOracle internal oracle;

    InterestRateModel internal irm;
    V3Vault internal vault;
    GaugeManager internal gm;
    V3Utils internal utils;
    AutoRangeAndCompound internal automation;
    AutoExit internal autoExit;
    PoolsideFactory internal psFactory;

    address internal constant OPERATOR = address(0x09E);
    address internal constant WITHDRAWER = address(0x999);

    function setUp() public {
        vm.warp(1_700_000_000);
        vm.roll(1000);

        weth = new PeriphERC20("WETH", "WETH");
        vm.deal(address(weth), 1_000 ether);
        usdc = new PeriphERC20("USDC", "USDC");
        aero = new PeriphERC20("AERO", "AERO");

        factory = new PeriphFactory();
        mainPool = new PeriphPool(address(weth), address(usdc), 60, 0);
        aeroUsdcPool = new PeriphPool(address(aero), address(usdc), 60, 0);
        aeroWethPool = new PeriphPool(address(aero), address(weth), 60, 0);
        factory.setPool(address(weth), address(usdc), 60, address(mainPool));
        factory.setPool(address(aero), address(usdc), 60, address(aeroUsdcPool));
        factory.setPool(address(aero), address(weth), 60, address(aeroWethPool));

        router = new PeriphUniversalRouter();
        npm = new PeriphNPM(address(factory), address(weth));
        rootSys = new PeriphAeroRootSystem(aero, 100);
        gFactory = new PeriphAeroGaugeFactory();
        gauge = new PeriphAeroGauge(npm, address(mainPool), rootSys, gFactory);
        mainPool.setGauge(address(gauge));

        oracle = new PeriphMockOracle();
        irm = new InterestRateModel(0, uint256(1) << 64, 0, 0);
        vault = new V3Vault(
            "Revert Aero USDC",
            "raUSDC",
            address(usdc),
            INonfungiblePositionManager(address(npm)),
            irm,
            oracle
        );
        vault.setLimits(0, 1_000_000_000e6, 1_000_000_000e6, 1_000_000_000e6, 1_000_000_000e6);
        uint32 cfX32 = uint32((uint256(1) << 32) * 80 / 100);
        vault.setTokenConfig(address(weth), cfX32, type(uint32).max);
        vault.setTokenConfig(address(usdc), cfX32, type(uint32).max);

        gm = new GaugeManager(
            INonfungiblePositionManager(address(npm)),
            IERC20(address(aero)),
            IVault(address(vault)),
            address(router),
            address(0x000000000000000000000000000000000000dEaD)
        );
        gm.setGauge(address(mainPool), address(gauge));
        gm.setRewardBasePool(address(usdc), address(aeroUsdcPool));
        gm.setRewardBasePool(address(weth), address(aeroWethPool));
        vault.setGaugeManager(address(gm));

        utils = new V3Utils(
            INonfungiblePositionManager(address(npm)),
            address(router),
            address(0x000000000000000000000000000000000000dEaD)
        );
        automation = new AutoRangeAndCompound(
            INonfungiblePositionManager(address(npm)),
            OPERATOR,
            WITHDRAWER,
            60,
            200,
            address(router),
            address(0x000000000000000000000000000000000000dEaD)
        );
        automation.setVault(address(vault));
        vault.setTransformer(address(automation), true);
        vault.setStakingPolicy(address(automation));
        gm.setCompoundModeSource(address(automation));

        autoExit = new AutoExit(
            INonfungiblePositionManager(address(npm)),
            OPERATOR,
            WITHDRAWER,
            60,
            200,
            address(router),
            address(0x000000000000000000000000000000000000dEaD)
        );

        psFactory = new PoolsideFactory(utils, vault, automation, autoExit);
        autoExit.setOperator(address(psFactory), true);
    }

    function _defaultMintParams(address t0, address t1, uint256 a0, uint256 a1)
        internal
        view
        returns (V3Utils.SwapAndMintParams memory)
    {
        return V3Utils.SwapAndMintParams({
            token0: IERC20(t0),
            token1: IERC20(t1),
            fee: 60,
            tickLower: -600,
            tickUpper: 600,
            amount0: a0,
            amount1: a1,
            recipient: address(0xDEAD),
            recipientNFT: address(0xDEAD),
            deadline: block.timestamp + 3600,
            swapSourceToken: IERC20(address(0)),
            amountIn0: 0,
            amountOut0Min: 0,
            swapData0: "",
            amountIn1: 0,
            amountOut1Min: 0,
            swapData1: "",
            amountAddMin0: 0,
            amountAddMin1: 0,
            returnData: ""
        });
    }

    function _defaultExitConfig() internal pure returns (AutoExit.PositionConfig memory) {
        return AutoExit.PositionConfig({
            isActive: true,
            token0Swap: false,
            token1Swap: false,
            token0TriggerTick: -1000,
            token1TriggerTick: 1000,
            token0SlippageX64: uint64((uint256(1) << 64) / 100),
            token1SlippageX64: uint64((uint256(1) << 64) / 100),
            onlyFees: false,
            maxRewardX64: uint64((uint256(1) << 64) / 20)
        });
    }

    /// @notice Verifies native ETH funding + leftover ETH wrapped to WETH for an ETH-rejecting contract beneficiary.
    function test_poolside_nativeEthCreate_safeForEthRejectingBeneficiary() public {
        RejectEthBeneficiary ben = new RejectEthBeneficiary();
        vm.deal(address(ben), 2 ether);
        usdc.mint(address(ben), 1_000_000);

        address t0 = mainPool.token0();
        address t1 = mainPool.token1();
        uint256 a0 = t0 == address(weth) ? 1 ether : 1_000_000;
        uint256 a1 = t1 == address(weth) ? 1 ether : 1_000_000;

        vm.prank(address(ben));
        usdc.approve(address(psFactory), 1_000_000);

        (uint256 tid, PoolsidePosition holder) = ben.createPosition{value: 1 ether}(
            psFactory, _defaultMintParams(t0, t1, a0, a1), _defaultExitConfig(), true
        );
        assertEq(uint256(holder.state()), uint256(PoolsidePosition.State.Active));
        assertEq(holder.beneficiary(), address(ben));
        assertEq(psFactory.activeHolder(tid), address(holder));
        assertEq(address(holder).balance, 0, "no stranded ETH in holder");

        // Send stray native ETH to holder and verify claimNative wraps to WETH for ETH-rejecting beneficiary
        vm.deal(address(holder), 0.25 ether);
        uint256 wethBefore = weth.balanceOf(address(ben));
        vm.prank(address(ben));
        holder.claimNative();
        assertEq(address(holder).balance, 0);
        assertEq(weth.balanceOf(address(ben)) - wethBefore, 0.25 ether);
    }

    /// @notice Verifies `PoolsideFactory._fund` rejects fee-on-transfer tokens cleanly (`UnsupportedToken`).
    function test_poolside_factory_rejectsFeeOnTransferToken() public {
        FeeOnTransferERC20 fot = new FeeOnTransferERC20();
        PeriphPool fotPool = new PeriphPool(address(fot), address(usdc), 60, 0);
        factory.setPool(address(fot), address(usdc), 60, address(fotPool));
        PeriphAeroGauge fotGauge = new PeriphAeroGauge(npm, address(fotPool), rootSys, gFactory);
        fotPool.setGauge(address(fotGauge));
        gm.setGauge(address(fotPool), address(fotGauge));

        address user = address(0x4444);
        fot.mint(user, 1_000_000);
        usdc.mint(user, 1_000_000);
        vm.startPrank(user);
        fot.approve(address(psFactory), 1_000_000);
        usdc.approve(address(psFactory), 1_000_000);

        address t0 = fotPool.token0();
        address t1 = fotPool.token1();

        vm.expectRevert(PoolsideFactory.UnsupportedToken.selector);
        psFactory.create(_defaultMintParams(t0, t1, 1_000_000, 1_000_000), _defaultExitConfig(), false);
        vm.stopPrank();
    }

    /// @notice Verifies manual escape hatch succeeds even when `autoExitEnabled = false` AND inside penalty window,
    ///         while automated `executeExit` is blocked by both guards.
    function test_poolside_manualEscapeLiveUnderPauseAndPenalty_autoExitBlocked() public {
        address user = address(0x5555);
        weth.mint(user, 1_000_000);
        usdc.mint(user, 1_000_000);
        vm.startPrank(user);
        weth.approve(address(psFactory), 1_000_000);
        usdc.approve(address(psFactory), 1_000_000);

        address t0 = mainPool.token0();
        address t1 = mainPool.token1();
        (uint256 tid, PoolsidePosition holder) =
            psFactory.create(_defaultMintParams(t0, t1, 1_000_000, 1_000_000), _defaultExitConfig(), true);

        // Default PeriphAeroGaugeFactory already enforces minStakeBlocks=10, penaltyRate=500; also disable autoExit
        holder.setAutoExitEnabled(false);
        vm.stopPrank();

        AutoExit.ExecuteParams memory exParams = AutoExit.ExecuteParams({
            tokenId: tid,
            swapData: "",
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            deadline: block.timestamp + 3600,
            rewardX64: 0
        });
        PoolsidePosition.SettlementSwap[] memory noSwaps = new PoolsidePosition.SettlementSwap[](0);

        // 1. Automated exit blocked by autoExitEnabled == false
        vm.prank(OPERATOR);
        vm.expectRevert(PoolsidePosition.InvalidState.selector);
        psFactory.executeExit(exParams, noSwaps);

        // 2. Re-enable autoExit: still blocked by InsidePenaltyWindow
        vm.prank(user);
        holder.setAutoExitEnabled(true);
        vm.prank(OPERATOR);
        vm.expectRevert(PoolsidePosition.InsidePenaltyWindow.selector);
        psFactory.executeExit(exParams, noSwaps);

        // 3. Re-disable autoExit; manual withdraw STILL succeeds unconditionally inside penalty window!
        vm.prank(user);
        holder.setAutoExitEnabled(false);
        vm.prank(user);
        holder.withdraw();

        assertEq(uint256(holder.state()), uint256(PoolsidePosition.State.Closed));
        assertEq(npm.ownerOf(tid), user);
        assertEq(psFactory.activeHolder(tid), address(0));
    }

    /// @notice Verifies `_settleBalances` handles overlap (`token0 == weth` + `weth` slot) AND failed swap quotes
    ///         by returning 100% of unconverted tokens in-kind to `beneficiary` without reverting.
    function test_poolside_settleBalances_overlapAndFailedQuoteFallback() public {
        address user = address(0x6666);
        weth.mint(user, 1_000_000);
        usdc.mint(user, 1_000_000);
        vm.startPrank(user);
        weth.approve(address(psFactory), 1_000_000);
        usdc.approve(address(psFactory), 1_000_000);

        address t0 = mainPool.token0();
        address t1 = mainPool.token1();
        (uint256 tid, PoolsidePosition holder) =
            psFactory.create(_defaultMintParams(t0, t1, 1_000_000, 1_000_000), _defaultExitConfig(), false);

        // Donate extra WETH + AERO to holder (WETH overlaps with token0/token1 slot!)
        weth.mint(address(holder), 500_000);
        aero.mint(address(holder), 10_000);

        // Supply intentionally broken quotes for WETH and AERO (must fail in try/catch & return in kind)
        PoolsidePosition.SettlementSwap[] memory badSwaps = new PoolsidePosition.SettlementSwap[](2);
        badSwaps[0] = PoolsidePosition.SettlementSwap({
            tokenIn: IERC20(address(weth)),
            amountIn: 500_000,
            minAmountOut: type(uint256).max,
            deadline: block.timestamp + 3600,
            swapData: hex"deadbeef"
        });
        badSwaps[1] = PoolsidePosition.SettlementSwap({
            tokenIn: IERC20(address(aero)),
            amountIn: 10_000,
            minAmountOut: type(uint256).max,
            deadline: block.timestamp + 3600,
            swapData: hex"deadbeef"
        });

        V3Utils.Instructions memory ins;
        ins.deadline = block.timestamp + 3600;
        holder.withdrawToAsset(ins, 0, badSwaps);
        vm.stopPrank();

        assertEq(uint256(holder.state()), uint256(PoolsidePosition.State.Closed));
        assertEq(weth.balanceOf(address(holder)), 0, "no stranded WETH");
        assertEq(aero.balanceOf(address(holder)), 0, "no stranded AERO");
        assertGe(weth.balanceOf(user), 500_000, "unconverted WETH returned in kind");
        assertEq(aero.balanceOf(user), 10_000, "unconverted AERO returned in kind");
        // Empty NFT still claimable post-close
        vm.prank(user);
        holder.claimNFT(user);
        assertEq(npm.ownerOf(tid), user);
    }

    /// @notice Verifies Cantina LEND-105 fix on Aero `V3Utils`:
    ///         - Arbitrary ETH sends revert with `NotWETH`.
    ///         - `nonfungiblePositionManager` ETH refund succeeds and stays isolated from user native-ETH mints.
    ///         - `withdrawETH` rejects non-owners and lets the owner sweep exact accumulated ETH.
    function test_v3Utils_aero_cantinaLend105_ethIsolationAndWithdraw() public {
        address attacker = address(0xBEEF);
        vm.deal(attacker, 1 ether);
        vm.prank(attacker);
        (bool ok,) = address(utils).call{value: 0.1 ether}("");
        assertFalse(ok, "arbitrary ETH send must revert with NotWETH");

        // Simulate Slipstream NPM refunding 0.3 ether of forced ETH into V3Utils
        vm.deal(address(npm), 0.3 ether);
        vm.prank(address(npm));
        (bool npmOk,) = address(utils).call{value: 0.3 ether}("");
        assertTrue(npmOk, "NPM ETH refund must succeed (Cantina LEND-105)");
        assertEq(address(utils).balance, 0.3 ether);

        // User native-ETH Poolside create runs cleanly without commingling with NPM-refunded ETH
        address user = address(0x7777);
        vm.deal(user, 1 ether);
        usdc.mint(user, 1_000_000);
        address t0 = mainPool.token0();
        address t1 = mainPool.token1();
        uint256 a0 = t0 == address(weth) ? 1 ether : 1_000_000;
        uint256 a1 = t1 == address(weth) ? 1 ether : 1_000_000;
        vm.startPrank(user);
        usdc.approve(address(psFactory), 1_000_000);
        psFactory.create{value: 1 ether}(_defaultMintParams(t0, t1, a0, a1), _defaultExitConfig(), false);
        vm.stopPrank();

        // Exact isolation: V3Utils still holds exactly the 0.3 ether NPM refund
        assertEq(address(utils).balance, 0.3 ether);

        // Non-owner cannot sweep ETH
        vm.prank(attacker);
        vm.expectRevert();
        utils.withdrawETH(attacker);

        // Owner sweeps exact 0.3 ether leaving 0
        address treasury = address(0x9999);
        utils.withdrawETH(treasury);
        assertEq(address(utils).balance, 0);
        assertEq(treasury.balance, 0.3 ether);
    }

    /// @notice Verifies Aero `Transformer._validateCaller` hardening:
    ///         external callers cannot invoke `V3Utils.execute` on an NFT transiently owned by `V3Utils`.
    function test_v3Utils_aero_validateCaller_blocksTransientOwnerHijack() public {
        address owner = address(0x8888);
        weth.mint(owner, 1_000_000);
        usdc.mint(owner, 1_000_000);
        address t0 = mainPool.token0();
        address t1 = mainPool.token1();

        vm.startPrank(owner);
        weth.approve(address(npm), 1_000_000);
        usdc.approve(address(npm), 1_000_000);
        (uint256 tid,,,) = npm.mint(
            Swapper.AerodromeMintParams({
                token0: t0,
                token1: t1,
                tickSpacing: 60,
                tickLower: -600,
                tickUpper: 600,
                amount0Desired: 1_000_000,
                amount1Desired: 1_000_000,
                amount0Min: 0,
                amount1Min: 0,
                recipient: address(utils),
                deadline: block.timestamp + 3600,
                sqrtPriceX96: 0
            })
        );
        vm.stopPrank();

        assertEq(npm.ownerOf(tid), address(utils));

        V3Utils.Instructions memory ins;
        ins.whatToDo = V3Utils.WhatToDo.WITHDRAW_AND_COLLECT_AND_SWAP;
        ins.feeAmount0 = type(uint128).max;
        ins.feeAmount1 = type(uint128).max;
        ins.recipient = address(0xBEEF);
        ins.deadline = block.timestamp + 3600;

        vm.prank(address(0xBEEF));
        vm.expectRevert(Constants.Unauthorized.selector);
        utils.execute(tid, ins);
    }

    /// @notice Verifies `V3Utils.swap` (`SameToken` guard + empty-swapData full refund) and
    ///         `V3Utils.execute(WITHDRAW_AND_COLLECT_AND_SWAP)` with `targetToken == address(0)` conservation.
    function test_v3Utils_aero_swapAndWithdrawZeroTargetConservation() public {
        address user = address(0xAAAA);
        weth.mint(user, 500_000);
        usdc.mint(user, 500_000);

        // 1. SameToken guard
        vm.startPrank(user);
        weth.approve(address(utils), 500_000);
        vm.expectRevert(Constants.SameToken.selector);
        utils.swap(
            V3Utils.SwapParams({
                tokenIn: IERC20(address(weth)),
                tokenOut: IERC20(address(weth)),
                amountIn: 100_000,
                minAmountOut: 0,
                recipient: user,
                swapData: "",
                unwrap: false
            })
        );

        // 2. Empty swapData returns 100% of amountIn to recipient (0 stranded in V3Utils)
        uint256 wethBefore = weth.balanceOf(user);
        uint256 out = utils.swap(
            V3Utils.SwapParams({
                tokenIn: IERC20(address(weth)),
                tokenOut: IERC20(address(usdc)),
                amountIn: 100_000,
                minAmountOut: 0,
                recipient: user,
                swapData: "",
                unwrap: false
            })
        );
        assertEq(out, 0);
        assertEq(weth.balanceOf(user), wethBefore);
        assertEq(weth.balanceOf(address(utils)), 0);

        // 3. WITHDRAW_AND_COLLECT_AND_SWAP with targetToken == address(0) returns both tokens in kind
        address t0 = mainPool.token0();
        address t1 = mainPool.token1();
        weth.approve(address(npm), 200_000);
        usdc.approve(address(npm), 200_000);
        (uint256 tid, uint128 liq,,) = npm.mint(
            Swapper.AerodromeMintParams({
                token0: t0,
                token1: t1,
                tickSpacing: 60,
                tickLower: -600,
                tickUpper: 600,
                amount0Desired: 200_000,
                amount1Desired: 200_000,
                amount0Min: 0,
                amount1Min: 0,
                recipient: user,
                deadline: block.timestamp + 3600,
                sqrtPriceX96: 0
            })
        );
        npm.approve(address(utils), tid);

        V3Utils.Instructions memory ins;
        ins.whatToDo = V3Utils.WhatToDo.WITHDRAW_AND_COLLECT_AND_SWAP;
        ins.targetToken = address(0);
        ins.liquidity = liq;
        ins.feeAmount0 = type(uint128).max;
        ins.feeAmount1 = type(uint128).max;
        ins.recipient = user;
        ins.deadline = block.timestamp + 3600;
        utils.execute(tid, ins);
        vm.stopPrank();

        assertEq(weth.balanceOf(address(utils)), 0, "zero WETH stranded in V3Utils");
        assertEq(usdc.balanceOf(address(utils)), 0, "zero USDC stranded in V3Utils");
        assertEq(weth.balanceOf(user), 500_000, "full WETH conserved");
        assertEq(usdc.balanceOf(user), 500_000, "full USDC conserved");
    }
}
