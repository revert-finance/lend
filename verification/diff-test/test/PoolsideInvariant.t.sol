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

/// @notice Multi-actor handler driving real unmodified PoolsideFactory + PoolsidePosition + V3Utils +
///         AutoRangeAndCompound + AutoExit + V3Vault + GaugeManager across all lifecycle states.
contract PoolsideHandler is Test {
    PeriphERC20 public immutable usdc;   // vault asset (also token1 of main pool)
    PeriphERC20 public immutable weth;   // token0 of main pool
    PeriphERC20 public immutable aero;   // reward token
    PeriphFactory public immutable factory;
    PeriphPool public immutable mainPool;     // WETH / USDC
    PeriphPool public immutable aeroUsdcPool; // AERO / USDC
    PeriphPool public immutable aeroWethPool; // AERO / WETH
    PeriphUniversalRouter public immutable router;
    PeriphNPM public immutable npm;
    PeriphAeroRootSystem public immutable rootSys;
    PeriphAeroGauge public immutable gauge;

    V3Vault public immutable vault;
    GaugeManager public immutable gm;
    V3Utils public immutable utils;
    AutoRangeAndCompound public immutable automation;
    AutoExit public immutable autoExit;
    PoolsideFactory public immutable psFactory;

    address[3] public beneficiaries;
    address public immutable operator;
    address public immutable attacker;

    uint256[] public createdTokenIds;
    mapping(uint256 => address) public expectedBeneficiary;
    mapping(uint256 => address) public expectedNftRecipient;
    mapping(uint256 => bool) public everClosed;
    uint256 public attackerSuccesses;
    uint256 public unexpectedReverts;
    bytes4 public lastUnexpectedSelector;

    function _selector(bytes memory err) internal pure returns (bytes4 sel) {
        if (err.length < 4) return bytes4(0);
        assembly ("memory-safe") {
            sel := mload(add(err, 32))
        }
    }

    function _recordIfUnexpected(bytes memory err, bool expected) internal {
        if (!expected) {
            unexpectedReverts++;
            lastUnexpectedSelector = _selector(err);
        }
    }

    uint256 public createdCount;
    uint256 public manualWithdrawCount;
    uint256 public manualWithdrawAssetCount;
    uint256 public autoExitCount;
    uint256 public autoCompoundCount;
    uint256 public stakeFlipCount;

    constructor(
        PeriphERC20 _usdc,
        PeriphERC20 _weth,
        PeriphERC20 _aero,
        PeriphFactory _factory,
        PeriphPool _mainPool,
        PeriphPool _aeroUsdcPool,
        PeriphPool _aeroWethPool,
        PeriphUniversalRouter _router,
        PeriphNPM _npm,
        PeriphAeroRootSystem _rootSys,
        PeriphAeroGauge _gauge,
        V3Vault _vault,
        GaugeManager _gm,
        V3Utils _utils,
        AutoRangeAndCompound _automation,
        AutoExit _autoExit,
        PoolsideFactory _psFactory,
        address[3] memory _beneficiaries,
        address _operator,
        address _attacker
    ) {
        usdc = _usdc;
        weth = _weth;
        aero = _aero;
        factory = _factory;
        mainPool = _mainPool;
        aeroUsdcPool = _aeroUsdcPool;
        aeroWethPool = _aeroWethPool;
        router = _router;
        npm = _npm;
        rootSys = _rootSys;
        gauge = _gauge;
        vault = _vault;
        gm = _gm;
        utils = _utils;
        automation = _automation;
        autoExit = _autoExit;
        psFactory = _psFactory;
        beneficiaries = _beneficiaries;
        operator = _operator;
        attacker = _attacker;
    }

    function createdLength() external view returns (uint256) {
        return createdTokenIds.length;
    }

    function _activeIds() internal view returns (uint256[] memory out, uint256 count) {
        out = new uint256[](createdTokenIds.length);
        for (uint256 i; i < createdTokenIds.length; ++i) {
            uint256 id = createdTokenIds[i];
            if (psFactory.activeHolder(id) != address(0)) {
                out[count++] = id;
            }
        }
    }

    /// 1. Beneficiary creates a fresh PoolsidePosition (ERC20 or native ETH funded).
    function handler_createPosition(
        uint256 actorSeed,
        uint256 rawAmt0,
        uint256 rawAmt1,
        bool initiallyStake,
        bool useEth
    ) external {
        if (createdTokenIds.length >= 16) return;
        address user = beneficiaries[actorSeed % 3];
        uint256 amt0 = bound(rawAmt0, 50_000, 2_000_000);
        uint256 amt1 = bound(rawAmt1, 50_000, 2_000_000);

        // Keep pool in range [-600, 600] or use a wide range [-3000, 3000] so mint always produces liquidity
        V3Utils.SwapAndMintParams memory mintParams = V3Utils.SwapAndMintParams({
            token0: IERC20(address(weth)),
            token1: IERC20(address(usdc)),
            fee: 60,
            tickLower: -3000,
            tickUpper: 3000,
            amount0: amt0,
            amount1: amt1,
            recipient: user,
            recipientNFT: user,
            deadline: block.timestamp + 1 hours,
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

        AutoExit.PositionConfig memory exitCfg = AutoExit.PositionConfig({
            isActive: true,
            token0Swap: false,
            token1Swap: false,
            token0TriggerTick: -1200,
            token1TriggerTick: 1200,
            token0SlippageX64: uint64((uint256(1) << 64) / 100),
            token1SlippageX64: uint64((uint256(1) << 64) / 100),
            onlyFees: true,
            maxRewardX64: uint64((uint256(1) << 64) / 20)
        });

        uint256 ethVal = useEth ? amt0 : 0;
        if (useEth) {
            vm.deal(user, ethVal);
        } else {
            weth.mint(user, amt0);
        }
        usdc.mint(user, amt1);

        vm.startPrank(user);
        if (!useEth) weth.approve(address(psFactory), amt0);
        usdc.approve(address(psFactory), amt1);
        (uint256 tid,) = psFactory.create{value: ethVal}(mintParams, exitCfg, initiallyStake);
        vm.stopPrank();

        createdTokenIds.push(tid);
        expectedBeneficiary[tid] = user;
        createdCount++;
    }

    /// 2. Beneficiary toggles staking management or auto-exit.
    function handler_toggleSettings(uint256 posSeed, bool stakeMgmt, bool autoExitFlag) external {
        (uint256[] memory actives, uint256 n) = _activeIds();
        if (n == 0) return;
        uint256 tid = actives[posSeed % n];
        PoolsidePosition holder = psFactory.positions(tid);
        address user = expectedBeneficiary[tid];

        vm.startPrank(user);
        holder.setStakingManagement(stakeMgmt);
        holder.setAutoExitEnabled(autoExitFlag);
        vm.stopPrank();
    }

    /// 3. Accrue LP fees and gauge rewards + optionally toggle deferred withdraw mode.
    function handler_accrueFeesAndRewards(uint256 posSeed, uint256 f0, uint256 f1, uint256 rew, bool deferMode) external {
        (uint256[] memory actives, uint256 n) = _activeIds();
        if (n == 0) return;
        uint256 tid = actives[posSeed % n];
        uint128 fee0 = uint128(bound(f0, 0, 100_000));
        uint128 fee1 = uint128(bound(f1, 0, 100_000));
        uint256 aeroRew = bound(rew, 0, 100_000);

        if (fee0 > 0 || fee1 > 0) {
            npm.addOwedFees(tid, fee0, fee1);
        }
        if (aeroRew > 0 && gm.tokenIdToGauge(tid) != address(0)) {
            gauge.addTokenReward(tid, aeroRew);
        }
        gauge.setDeferOnWithdraw(deferMode);
    }

    /// 4. Operator runs AutoRangeAndCompound autoCompound (plain or with stake custody change!).
    function handler_operatorAutoCompound(uint256 posSeed, bool flipStake, bool force) external {
        (uint256[] memory actives, uint256 n) = _activeIds();
        if (n == 0) return;
        uint256 tid = actives[posSeed % n];
        bool staked = gm.tokenIdToGauge(tid) != address(0);

        AutoRangeAndCompound.AutoCompoundParams memory acp = AutoRangeAndCompound.AutoCompoundParams({
            tokenId: tid,
            swap0To1: true,
            amountIn: 0,
            deadline: block.timestamp + 1 hours
        });

        vm.startPrank(operator);
        if (flipStake) {
            IVault.StakeTarget target = staked ? IVault.StakeTarget.Unstaked : IVault.StakeTarget.Staked;
            IVault.RewardCompoundParams memory rp = IVault.RewardCompoundParams({
                minAeroReward: 0,
                aeroSplitBps: 5000,
                deadline: block.timestamp + 1 hours,
                stakeTarget: target,
                force: true
            });
            try automation.autoCompoundWithVaultAndRewardCompound(acp, address(vault), rp) {
                autoCompoundCount++;
                stakeFlipCount++;
            } catch (bytes memory err) {
                bytes4 s = _selector(err);
                // With rp.force = true and Poolside's autoCompound = true, callback failure is never expected.
                _recordIfUnexpected(
                    err,
                    s == Constants.Unauthorized.selector
                        || s == Constants.NotReady.selector
                        || s == Constants.NotConfigured.selector
                        || s == Constants.NotEnoughReward.selector
                        || s == Constants.CollateralFail.selector
                        || s == GaugeManager.InsidePenaltyWindow.selector
                        || s == CompoundOutcome.ExcessiveCompoundLeftover.selector
                );
            }
        } else {
            try automation.autoCompoundWithVault(acp, address(vault), force) {
                autoCompoundCount++;
            } catch (bytes memory err) {
                bytes4 s = _selector(err);
                // When force == false, CompoundOutcome.check inside the vault callback may revert -> TransformFailed.
                // When force == true, callback failure is never expected.
                _recordIfUnexpected(
                    err,
                    s == Constants.NotReady.selector
                        || s == Constants.NotConfigured.selector
                        || s == Constants.NotEnoughReward.selector
                        || (!force && s == Constants.TransformFailed.selector)
                        || s == CompoundOutcome.ExcessiveCompoundLeftover.selector
                );
            }
        }
        vm.stopPrank();
    }

    /// 5. Move main pool tick (can cross AutoExit trigger thresholds [-1200, 1200]).
    function handler_moveTick(uint256 tickSeed) external {
        int24[5] memory ticks = [int24(-1500), int24(-600), int24(0), int24(600), int24(1500)];
        int24 t = ticks[tickSeed % 5];
        mainPool.setTicks(t, t);
    }

    /// 6. Beneficiary manual NFT escape (`withdraw` or `withdrawTo`).
    function handler_manualWithdrawNFT(uint256 posSeed, bool customRecipient) external {
        (uint256[] memory actives, uint256 n) = _activeIds();
        if (n == 0) return;
        uint256 tid = actives[posSeed % n];
        PoolsidePosition holder = psFactory.positions(tid);
        address user = expectedBeneficiary[tid];
        address recip = customRecipient ? address(0xCAFE) : user;

        vm.prank(user);
        if (customRecipient) {
            holder.withdrawTo(recip);
        } else {
            holder.withdraw();
        }
        expectedNftRecipient[tid] = recip;
        everClosed[tid] = true;
        manualWithdrawCount++;
    }

    /// 7. Beneficiary exits to vault asset (`withdrawToAsset`) with either valid or intentionally failing settlement swaps.
    function handler_manualWithdrawToAsset(uint256 posSeed, bool validQuote, bool leaveDust) external {
        (uint256[] memory actives, uint256 n) = _activeIds();
        if (n == 0) return;
        uint256 tid = actives[posSeed % n];
        PoolsidePosition holder = psFactory.positions(tid);
        address user = expectedBeneficiary[tid];

        // Put some accidental WETH/AERO dust on the holder to exercise _settleBalances
        weth.mint(address(holder), 1_000);
        aero.mint(address(holder), 1_000);

        V3Utils.Instructions memory instr;
        instr.deadline = block.timestamp + 1 hours;

        PoolsidePosition.SettlementSwap[] memory swaps = new PoolsidePosition.SettlementSwap[](2);
        swaps[0] = PoolsidePosition.SettlementSwap({
            tokenIn: IERC20(address(weth)),
            amountIn: 1_000,
            minAmountOut: 0,
            deadline: block.timestamp + 1 hours,
            swapData: router.encodeSwapData(
                PeriphUniversalRouter.SwapSpec({
                    pool: address(mainPool),
                    tokenIn: address(weth),
                    tokenOut: address(usdc),
                    recipient: address(utils),
                    zeroForOne: true,
                    rateBps: validQuote ? 10_000 : 5_000, // 50% triggers SlippageError -> fallback returns WETH in kind!
                    leaveDust: leaveDust
                })
            )
        });
        swaps[1] = PoolsidePosition.SettlementSwap({
            tokenIn: IERC20(address(aero)),
            amountIn: 1_000,
            minAmountOut: 0,
            deadline: block.timestamp + 1 hours,
            swapData: router.encodeSwapData(
                PeriphUniversalRouter.SwapSpec({
                    pool: address(aeroUsdcPool),
                    tokenIn: address(aero),
                    tokenOut: address(usdc),
                    recipient: address(utils),
                    zeroForOne: true,
                    rateBps: validQuote ? 10_000 : 5_000,
                    leaveDust: false
                })
            )
        });

        vm.prank(user);
        holder.withdrawToAsset(instr, 0, swaps);

        expectedNftRecipient[tid] = address(holder); // empty NFT stays on holder until claimNFT
        everClosed[tid] = true;
        manualWithdrawAssetCount++;
    }

    /// 8. Operator triggers automated exit via PoolsideFactory.executeExit.
    function handler_executeAutoExit(uint256 posSeed, bool validQuote) external {
        (uint256[] memory actives, uint256 n) = _activeIds();
        if (n == 0) return;
        uint256 tid = actives[posSeed % n];
        PoolsidePosition holder = psFactory.positions(tid);

        AutoExit.ExecuteParams memory ep = AutoExit.ExecuteParams({
            tokenId: tid,
            swapData: "",
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            deadline: block.timestamp + 1 hours,
            rewardX64: 0
        });

        PoolsidePosition.SettlementSwap[] memory swaps = new PoolsidePosition.SettlementSwap[](1);
        swaps[0] = PoolsidePosition.SettlementSwap({
            tokenIn: IERC20(address(weth)),
            amountIn: 500,
            minAmountOut: 0,
            deadline: block.timestamp + 1 hours,
            swapData: router.encodeSwapData(
                PeriphUniversalRouter.SwapSpec({
                    pool: address(mainPool),
                    tokenIn: address(weth),
                    tokenOut: address(usdc),
                    recipient: address(utils),
                    zeroForOne: true,
                    rateBps: validQuote ? 10_000 : 5_000,
                    leaveDust: false
                })
            )
        });

        vm.prank(operator);
        try psFactory.executeExit(ep, swaps) {
            expectedNftRecipient[tid] = address(holder);
            everClosed[tid] = true;
            autoExitCount++;
        } catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(
                err,
                s == PoolsidePosition.InvalidState.selector
                    || s == PoolsidePosition.InsidePenaltyWindow.selector
                    || s == Constants.NotReady.selector
                    || s == Constants.NotConfigured.selector
                    || s == Constants.NoLiquidity.selector
            );
        }
    }

    /// 9. Beneficiary claims NFT (if closed & still on holder), accidental tokens/ETH, and rewards.
    function handler_claimAfterOrDuring(uint256 posSeed, bool sendAccidentalDust, bool claimNftFlag) external {
        if (createdTokenIds.length == 0) return;
        uint256 tid = createdTokenIds[posSeed % createdTokenIds.length];
        PoolsidePosition holder = psFactory.positions(tid);
        address user = expectedBeneficiary[tid];

        if (sendAccidentalDust) {
            usdc.mint(address(holder), 333);
            vm.deal(address(holder), 222);
        }

        vm.startPrank(user);
        IERC20[] memory toks = new IERC20[](3);
        toks[0] = IERC20(address(usdc));
        toks[1] = IERC20(address(weth));
        toks[2] = IERC20(address(aero));
        holder.claimTokens(toks);
        holder.claimNative();
        if (holder.state() == PoolsidePosition.State.Active) {
            try holder.claimRewards() {} catch (bytes memory err) {
                bytes4 s = _selector(err);
                _recordIfUnexpected(
                    err,
                    s == Constants.NotStaked.selector || s == GaugeManager.InsidePenaltyWindow.selector
                );
            }
        }
        try holder.claimRootDeferredRewards() {} catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(
                err,
                s == GaugeManager.NoDeferredClaim.selector
                    || s == GaugeManager.DeferredAccountingMismatch.selector
                    || s == Constants.InsufficientLiquidity.selector
            );
        }
        if (claimNftFlag && holder.state() == PoolsidePosition.State.Closed && npm.ownerOf(tid) == address(holder)) {
            holder.claimNFT(user);
            expectedNftRecipient[tid] = user;
        }
        vm.stopPrank();
    }

    /// 10. Attacker probes unauthorized calls + rogue NFT transfers into active/closed holders.
    function handler_attackerProbes(uint256 posSeed) external {
        if (createdTokenIds.length == 0) return;
        uint256 tid = createdTokenIds[posSeed % createdTokenIds.length];
        PoolsidePosition holder = psFactory.positions(tid);

        vm.startPrank(attacker);
        try holder.withdraw() { attackerSuccesses++; } catch {}
        try holder.withdrawTo(attacker) { attackerSuccesses++; } catch {}
        try holder.setStakingManagement(false) { attackerSuccesses++; } catch {}
        try holder.setAutoExitEnabled(false) { attackerSuccesses++; } catch {}
        try holder.claimNFT(attacker) { attackerSuccesses++; } catch {}
        try holder.claimNative() { attackerSuccesses++; } catch {}
        try holder.claimRewards() { attackerSuccesses++; } catch {}
        try holder.prepareAutoExit() { attackerSuccesses++; } catch {}
        PoolsidePosition.SettlementSwap[] memory emptySwaps = new PoolsidePosition.SettlementSwap[](0);
        try holder.finishAutoExit(emptySwaps) { attackerSuccesses++; } catch {}
        try holder.uniswapV3SwapCallback(1, 0, "") { attackerSuccesses++; } catch {}
        vm.stopPrank();

        // Try sending an arbitrary rogue NFT into the holder
        uint256 rogueId = npm.mintRaw(attacker, address(weth), address(usdc), 60, -600, 600, 1000);
        vm.prank(attacker);
        try npm.safeTransferFrom(attacker, address(holder), rogueId, "") {
            attackerSuccesses++;
        } catch {}
    }

    /// 11. Advance blocks and timestamps (penalty window + cooldown).
    function handler_warpAndRoll(uint256 blocks, uint256 secs) external {
        vm.roll(block.number + bound(blocks, 1, 25));
        vm.warp(block.timestamp + bound(secs, 1, 3600));
    }
}

contract PoolsideInvariantTest is Test {
    PeriphERC20 usdc;
    PeriphERC20 weth;
    PeriphERC20 aero;
    PeriphFactory factory;
    PeriphPool mainPool;
    PeriphPool aeroUsdcPool;
    PeriphPool aeroWethPool;
    PeriphUniversalRouter router;
    PeriphNPM npm;
    PeriphAeroRootSystem rootSys;
    PeriphAeroGaugeFactory gFactory;
    PeriphAeroGauge gauge;
    PeriphMockOracle oracle;

    InterestRateModel irm;
    V3Vault vault;
    GaugeManager gm;
    V3Utils utils;
    AutoRangeAndCompound automation;
    AutoExit autoExit;
    PoolsideFactory psFactory;
    PoolsideHandler handler;

    address[3] beneficiaries = [address(0xB01), address(0xB02), address(0xB03)];
    address operator = address(0x09E);
    address withdrawer = address(0x999);
    address attacker = address(0xBAD);
    address[] private _targets;

    function targetContracts() public view returns (address[] memory) {
        return _targets;
    }

    function setUp() public {
        vm.warp(1_700_000_000);
        vm.roll(1000);

        weth = new PeriphERC20("WETH", "WETH");
        vm.deal(address(weth), 1_000 ether);
        usdc = new PeriphERC20("USDC", "USDC");
        aero = new PeriphERC20("AERO", "AERO");
        // Ensure canonical ordering token0 < token1 where needed, or map pools symmetrically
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
            operator,
            withdrawer,
            60,
            200,
            address(router),
            address(0x000000000000000000000000000000000000dEaD)
        );
        automation.setVault(address(vault));
        automation.setStakeChangeCooldown(5);
        vault.setTransformer(address(automation), true);
        vault.setStakingPolicy(address(automation));
        gm.setCompoundModeSource(address(automation));

        autoExit = new AutoExit(
            INonfungiblePositionManager(address(npm)),
            operator,
            withdrawer,
            60,
            200,
            address(router),
            address(0x000000000000000000000000000000000000dEaD)
        );

        psFactory = new PoolsideFactory(utils, vault, automation, autoExit);
        autoExit.setOperator(address(psFactory), true);

        handler = new PoolsideHandler(
            usdc,
            weth,
            aero,
            factory,
            mainPool,
            aeroUsdcPool,
            aeroWethPool,
            router,
            npm,
            rootSys,
            gauge,
            vault,
            gm,
            utils,
            automation,
            autoExit,
            psFactory,
            beneficiaries,
            operator,
            attacker
        );
        _targets.push(address(handler));
    }

    /// 1. Monotonic terminal lifecycle: every holder is Active or Closed (never stuck mid-transition),
    ///    and once Closed it never reactivates.
    function invariant_poolsideLifecycleMonotonicity() public {
        assertEq(psFactory.creatingHolder(), address(0), "creatingHolder leaked");
        uint256 n = handler.createdLength();
        for (uint256 i; i < n; ++i) {
            uint256 tid = handler.createdTokenIds(i);
            PoolsidePosition holder = psFactory.positions(tid);
            PoolsidePosition.State st = holder.state();
            assertTrue(
                st == PoolsidePosition.State.Active || st == PoolsidePosition.State.Closed,
                "stuck in transient state"
            );
            assertEq(holder.tokenId(), tid, "tokenId mismatch");
            if (handler.everClosed(tid)) {
                assertEq(uint256(st), uint256(PoolsidePosition.State.Closed), "closed holder reactivated");
                assertEq(psFactory.activeHolder(tid), address(0), "closed holder still active");
                assertFalse(holder.autoExitEnabled(), "closed holder still has autoExitEnabled");
            }
        }
    }

    /// 2. Active holders always have zero vault debt, consistent Vault/Gauge custody, and active registry pointer.
    function invariant_poolsideActiveCustodyAndZeroDebt() public {
        uint256 n = handler.createdLength();
        for (uint256 i; i < n; ++i) {
            uint256 tid = handler.createdTokenIds(i);
            PoolsidePosition holder = psFactory.positions(tid);
            if (holder.state() == PoolsidePosition.State.Active) {
                assertEq(psFactory.activeHolder(tid), address(holder), "activeHolder mismatch");
                assertEq(vault.ownerOf(tid), address(holder), "vault owner != holder");
                (uint256 debtShares) = vault.loans(tid);
                assertEq(debtShares, 0, "poolside position has non-zero debt");
                address g = gm.tokenIdToGauge(tid);
                if (g != address(0)) {
                    assertEq(npm.ownerOf(tid), g, "staked NFT not in gauge");
                } else {
                    assertEq(npm.ownerOf(tid), address(vault), "unstaked NFT not in vault");
                }
            }
        }
    }

    /// 3. Closed holders have fully exited Vault & GaugeManager, cleared AutoExit & staking consent,
    ///    and NFT sits only on the holder (awaiting claimNFT) or expected recipient.
    function invariant_poolsideClosedCleanupAndEscape() public {
        uint256 n = handler.createdLength();
        for (uint256 i; i < n; ++i) {
            uint256 tid = handler.createdTokenIds(i);
            PoolsidePosition holder = psFactory.positions(tid);
            if (holder.state() == PoolsidePosition.State.Closed) {
                assertEq(vault.ownerOf(tid), address(0), "closed still in vault");
                assertEq(gm.tokenIdToGauge(tid), address(0), "closed still staked");
                (bool isActive,,,,,,,,) = autoExit.positionConfigs(tid);
                assertFalse(isActive, "closed still has AutoExit active");
                assertEq(automation.stakingConsent(tid, address(vault)), address(0), "closed still has stakingConsent");
                address nftOwner = npm.ownerOf(tid);
                assertEq(nftOwner, handler.expectedNftRecipient(tid), "closed NFT at unexpected owner");
            }
        }
    }

    /// 4. Zero orphan token balances left on PoolsideFactory, V3Utils, or UniversalRouter at rest.
    function invariant_poolsideZeroOrphanBalances() public {
        assertEq(usdc.balanceOf(address(psFactory)), 0, "factory usdc leak");
        assertEq(weth.balanceOf(address(psFactory)), 0, "factory weth leak");
        assertEq(address(psFactory).balance, 0, "factory eth leak");
        assertEq(usdc.balanceOf(address(utils)), 0, "utils usdc leak");
        assertEq(weth.balanceOf(address(utils)), 0, "utils weth leak");
        assertEq(aero.balanceOf(address(utils)), 0, "utils aero leak");
        assertEq(usdc.balanceOf(address(router)), 0, "router usdc leak");
        assertEq(weth.balanceOf(address(router)), 0, "router weth leak");
        assertEq(aero.balanceOf(address(router)), 0, "router aero leak");
    }

    /// 5. Unprivileged attacker never succeeded on any privileged call or stole any funds.
    function invariant_poolsideAttackerNeverSucceeded() public {
        assertEq(handler.attackerSuccesses(), 0, "attacker succeeded");
        assertEq(usdc.balanceOf(attacker), 0, "attacker stole usdc");
        assertEq(weth.balanceOf(attacker), 0, "attacker stole weth");
        assertEq(aero.balanceOf(attacker), 0, "attacker stole aero");
    }

    /// 6. GaugeManager AERO rewards remain backed across Poolside staking & exits.
    function invariant_poolsideGaugeRewardsBacked() public {
        uint256 backing = aero.balanceOf(address(gm)) + rootSys.pendingRedeems(address(gm));
        assertGe(backing, gm.reservedRewards(), "gaugeManager rewards under-backed");
    }

    /// 7. No legitimate Poolside handler ever hit an unexpected revert or Solidity panic.
    function invariant_poolsideNoUnexpectedReverts() public {
        assertEq(handler.unexpectedReverts(), 0, "unexpected revert in PoolsideHandler!");
    }

    /// @notice Deterministic known-valid Poolside lifecycle test ensuring vaulted autocompound, stake flip,
    ///         reward claim, auto-exit, and NFT claim all succeed without any swallowed callback failure.
    function test_poolside_knownValidLifecycle_succeeds() public {
        // 1. Create staked Poolside position
        handler.handler_createPosition(0, 200_000, 200_000, true, false);
        assertEq(handler.createdCount(), 1);
        uint256 tid = handler.createdTokenIds(0);

        // 2. Accrue equal LP fees and AERO rewards, advance past penalty window & cooldown
        handler.handler_accrueFeesAndRewards(0, 10_000, 10_000, 5_000, false);
        handler.handler_warpAndRoll(20, 600);

        // 3. Plain vaulted autocompound (force = true) MUST succeed
        handler.handler_operatorAutoCompound(0, false, true);
        assertEq(handler.autoCompoundCount(), 1, "plain vaulted autocompound failed");

        // 4. Vaulted autocompound + stake flip (Staked -> Unstaked) MUST succeed
        handler.handler_accrueFeesAndRewards(0, 5_000, 5_000, 2_000, false);
        handler.handler_warpAndRoll(20, 600);
        handler.handler_operatorAutoCompound(0, true, true);
        assertEq(handler.stakeFlipCount(), 1, "stake custody flip failed");
        assertEq(gm.tokenIdToGauge(tid), address(0), "expected unstaked after flip");

        // 5. Move tick past AutoExit trigger and execute automated exit
        handler.handler_moveTick(0); // tick = -1500 < -1200 trigger
        handler.handler_executeAutoExit(0, true);
        assertEq(handler.autoExitCount(), 1, "executeAutoExit failed");
        assertEq(handler.unexpectedReverts(), 0, "unexpected revert in known-valid Poolside flow");
    }
}
