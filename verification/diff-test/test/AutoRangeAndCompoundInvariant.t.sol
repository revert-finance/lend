// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "aero-lend/V3Vault.sol";
import "aero-lend/InterestRateModel.sol";
import "aero-lend/GaugeManager.sol";
import "aero-lend/transformers/AutoRangeAndCompound.sol";
import "./AeroPeripheryMocks.sol";

/// @notice Multi-actor stateful handler exercising real unmodified AutoRangeAndCompound + V3Vault + GaugeManager
///         across direct wallet positions, vaulted positions, NFT replacements, fee/reward autocompounding,
///         owner transfers/re-deposits, staking consent opt-in/revocation, cooldown/penalty enforcement, and admin caps.
contract AutoRangeHandler is Test {
    uint256 internal constant Q64 = uint256(1) << 64;

    PeriphERC20 public immutable usdc;
    PeriphERC20 public immutable weth;
    PeriphERC20 public immutable aero;
    PeriphPool public immutable mainPool;
    PeriphUniversalRouter public immutable router;
    PeriphNPM public immutable npm;
    PeriphAeroRootSystem public immutable rootSys;
    PeriphAeroGauge public immutable gauge;

    V3Vault public immutable vault;
    GaugeManager public immutable gm;
    AutoRangeAndCompound public immutable automation;

    address[3] public owners;
    address public immutable operator;
    address public immutable withdrawer;
    address public immutable admin;
    address public immutable attacker;

    uint256[] public liveTokenIds;
    uint256[] public replacedTokenIds;
    mapping(uint256 => bool) public isReplaced;
    mapping(uint256 => bool) public replacedInVault;
    mapping(uint256 => bool) public everInVault;

    // Ghost variables for strict protocol invariants
    uint64 public minObservedTotalRewardX64;
    uint64 public minObservedSimpleRewardX64;
    uint256 public trackedProtocolFee0;
    uint256 public trackedProtocolFee1;
    uint256 public refundViolations;
    uint256 public unexpectedSuccesses;
    uint256 public stakeFlipViolations;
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

    function _isExpectedRangeRevert(bytes4 s, bool allowTransformFailed) internal pure returns (bool) {
        return s == Constants.NotConfigured.selector
            || s == Constants.NotReady.selector
            || s == VaultLib.NotReady.selector
            || s == Constants.SameRange.selector
            || s == Constants.SwapAmountTooLarge.selector
            || s == Constants.Unauthorized.selector
            || (allowTransformFailed && s == Constants.TransformFailed.selector)
            || s == Constants.CollateralFail.selector
            || s == Constants.TWAPCheckFailed.selector
            || s == Constants.SlippageError.selector
            || s == Constants.NotEnoughReward.selector
            || s == GaugeManager.InsidePenaltyWindow.selector
            || s == CompoundOutcome.ExcessiveCompoundLeftover.selector;
    }

    function _rangeCallbackMayRevert(uint256 tid, bool doSwap) internal view returns (bool) {
        (,, int32 ltd, int32 utd,,,,,,,,) = automation.positionConfigs(tid);
        if (ltd == utd) return true; // NotConfigured inside execute()
        if (doSwap) return true; // SwapAmountTooLarge / SlippageError inside execute()
        (,,,,, int24 tickLower, int24 tickUpper,,,,,) = npm.positions(tid);
        int24 curTick = mainPool.currentTick();
        int24 baseTick = curTick - (((curTick % 60) + 60) % 60);
        return baseTick + ltd == tickLower && baseTick + utd == tickUpper; // SameRange inside execute()
    }

    uint256 public rangeChangeCount;
    uint256 public autoCompoundCount;
    uint256 public stakeFlipCount;
    uint256 public ownerSwapCount;

    constructor(
        PeriphERC20 _usdc,
        PeriphERC20 _weth,
        PeriphERC20 _aero,
        PeriphPool _mainPool,
        PeriphUniversalRouter _router,
        PeriphNPM _npm,
        PeriphAeroRootSystem _rootSys,
        PeriphAeroGauge _gauge,
        V3Vault _vault,
        GaugeManager _gm,
        AutoRangeAndCompound _automation,
        address[3] memory _owners,
        address _operator,
        address _withdrawer,
        address _admin,
        address _attacker
    ) {
        usdc = _usdc;
        weth = _weth;
        aero = _aero;
        mainPool = _mainPool;
        router = _router;
        npm = _npm;
        rootSys = _rootSys;
        gauge = _gauge;
        vault = _vault;
        gm = _gm;
        automation = _automation;
        owners = _owners;
        operator = _operator;
        withdrawer = _withdrawer;
        admin = _admin;
        attacker = _attacker;

        minObservedTotalRewardX64 = automation.totalRewardX64();
        minObservedSimpleRewardX64 = automation.simpleRewardX64();
    }

    function liveLength() external view returns (uint256) { return liveTokenIds.length; }
    function replacedLength() external view returns (uint256) { return replacedTokenIds.length; }

    /// 1. Mint a fresh LP NFT (either wallet-owned or deposited into V3Vault) and configure AutoRangeAndCompound.
    function handler_mintAndConfigure(
        uint256 ownerSeed,
        bool inVault,
        bool rangeActive,
        bool autoCompoundFlag,
        bool onlyFees,
        bool simpleMode,
        bool stakeOptIn,
        bool initiallyStake
    ) external {
        if (liveTokenIds.length >= 16) return;
        address user = owners[ownerSeed % 3];
        uint256 tid = npm.mintRaw(user, address(weth), address(usdc), 60, -600, 600, 500_000);

        AutoRangeAndCompound.PositionConfig memory cfg = AutoRangeAndCompound.PositionConfig({
            lowerTickLimit: 0,
            upperTickLimit: 0,
            lowerTickDelta: rangeActive ? int32(-600) : int32(0),
            upperTickDelta: rangeActive ? int32(600) : int32(0),
            token0SlippageX64: uint64(Q64 / 50), // 2%
            token1SlippageX64: uint64(Q64 / 50), // 2%
            onlyFees: onlyFees,
            autoCompound: autoCompoundFlag,
            maxRewardX64: uint64(Q64 / 20), // 5%
            autoCompoundMin0: 0,
            autoCompoundMin1: 0,
            autoCompoundRewardMin: 0
        });
        AutoRangeAndCompound.CompoundMode mode = simpleMode
            ? AutoRangeAndCompound.CompoundMode.Simple
            : AutoRangeAndCompound.CompoundMode.Advanced;

        vm.startPrank(user);
        if (inVault) {
            npm.safeTransferFrom(user, address(vault), tid, abi.encode(user));
            vault.approveTransform(tid, address(automation), true);
            automation.configToken(tid, address(vault), cfg, mode);
            if (stakeOptIn) {
                automation.configStakingManagement(tid, address(vault), true);
            }
            if (initiallyStake) {
                vault.stakePosition(tid);
            }
            everInVault[tid] = true;
        } else {
            npm.setApprovalForAll(address(automation), true);
            automation.configToken(tid, address(0), cfg, mode);
        }
        vm.stopPrank();

        liveTokenIds.push(tid);
    }

    /// 2. Accrue LP fees and AERO gauge rewards.
    function handler_accrueFeesAndRewards(uint256 posSeed, uint256 f0, uint256 f1, uint256 rew) external {
        if (liveTokenIds.length == 0) return;
        uint256 tid = liveTokenIds[posSeed % liveTokenIds.length];
        uint128 fee0 = uint128(bound(f0, 0, 200_000));
        uint128 fee1 = uint128(bound(f1, 0, 200_000));
        uint256 aeroRew = bound(rew, 0, 100_000);

        if (fee0 > 0 || fee1 > 0) npm.addOwedFees(tid, fee0, fee1);
        if (aeroRew > 0 && gm.tokenIdToGauge(tid) != address(0)) {
            gauge.addTokenReward(tid, aeroRew);
        }
    }

    /// 3. Move main pool tick (in-range or out-of-range for [-600, 600] / adjusted ranges).
    function handler_moveTick(uint256 tickSeed) external {
        int24[7] memory ticks = [int24(-1800), int24(-900), int24(-300), int24(0), int24(300), int24(900), int24(1800)];
        int24 t = ticks[tickSeed % 7];
        mainPool.setTicks(t, t);
    }

    /// 4. Operator executes range adjustment (direct, vault plain, or vault + reward compound + optional stake flip).
    function handler_executeRangeChange(
        uint256 posSeed,
        uint256 rewardPct,
        uint256 stakeTargetSeed,
        bool doSwap
    ) external {
        if (liveTokenIds.length == 0) return;
        uint256 idx = posSeed % liveTokenIds.length;
        uint256 tid = liveTokenIds[idx];

        address vOwner = vault.ownerOf(tid);
        bool inVault = vOwner != address(0);
        bool stakedBefore = inVault && gm.tokenIdToGauge(tid) != address(0);
        address consentBefore = inVault ? automation.stakingConsent(tid, address(vault)) : address(0);
        uint256 lastChangeBefore = automation.lastStakeChangeBlock(tid);
        uint256 penaltyEndBefore = stakedBefore ? gm.penaltyWindowEnd(tid) : 0;

        uint256 nextIdBefore = npm.nextId();
        (,,,,,, bool onlyFees,,,,,) = automation.positionConfigs(tid);
        (,,,,,,,,,, uint128 owed0Before, uint128 owed1Before) = npm.positions(tid);
        address realOwner = inVault ? vOwner : npm.ownerOf(tid);
        uint256 owner0Before = weth.balanceOf(realOwner) + realOwner.balance;
        uint256 owner1Before = usdc.balanceOf(realOwner);
        npm.clearCallerAccounting(address(automation));

        AutoRangeAndCompound.ExecuteParams memory ep = AutoRangeAndCompound.ExecuteParams({
            tokenId: tid,
            swap0To1: true,
            amountIn: doSwap ? 10_000 : 0,
            swapData: doSwap
                ? router.encodeSwapData(
                    PeriphUniversalRouter.SwapSpec({
                        pool: address(mainPool),
                        tokenIn: address(weth),
                        tokenOut: address(usdc),
                        recipient: address(automation),
                        zeroForOne: true,
                        rateBps: 10_000,
                        leaveDust: false
                    })
                )
                : bytes(""),
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            amountAddMin0: 0,
            amountAddMin1: 0,
            deadline: block.timestamp + 1 hours,
            rewardX64: uint64(bound(rewardPct, 0, Q64 / 20))
        });

        bool ok;
        bool allowTransformFail = _rangeCallbackMayRevert(tid, doSwap);
        IVault.StakeTarget target = IVault.StakeTarget(stakeTargetSeed % 3);
        vm.startPrank(operator);
        if (!inVault) {
            try automation.execute(ep) { ok = true; } catch (bytes memory err) {
                _recordIfUnexpected(err, _isExpectedRangeRevert(_selector(err), false));
            }
        } else if (target == IVault.StakeTarget.Keep) {
            try automation.executeWithVault(ep, address(vault)) { ok = true; } catch (bytes memory err) {
                _recordIfUnexpected(err, _isExpectedRangeRevert(_selector(err), allowTransformFail));
            }
        } else {
            IVault.RewardCompoundParams memory rp = IVault.RewardCompoundParams({
                minAeroReward: 0,
                aeroSplitBps: 5000,
                deadline: block.timestamp + 1 hours,
                stakeTarget: target,
                force: true
            });
            try automation.executeWithVaultAndRewardCompound(ep, address(vault), rp) { ok = true; }
            catch (bytes memory err) {
                _recordIfUnexpected(err, _isExpectedRangeRevert(_selector(err), allowTransformFail));
            }
        }
        vm.stopPrank();

        if (!ok) return;

        // Derive expected protocol fees independently from configured reward rate and owed/minted amounts
        // (never from automation's retained token balances!).
        uint256 mintAdded0 = npm.lastMintAmount0(address(automation));
        uint256 mintAdded1 = npm.lastMintAmount1(address(automation));
        uint256 expectedFee0 = (onlyFees ? uint256(owed0Before) : mintAdded0) * ep.rewardX64 / Q64;
        uint256 expectedFee1 = (onlyFees ? uint256(owed1Before) : mintAdded1) * ep.rewardX64 / Q64;
        trackedProtocolFee0 += expectedFee0;
        trackedProtocolFee1 += expectedFee1;

        // When no swap and no GaugeManager reward compound ran, independently verify exact user refund
        if (!doSwap && !stakedBefore) {
            uint256 col0 = npm.lastCollectAmount0(address(automation));
            uint256 col1 = npm.lastCollectAmount1(address(automation));
            uint256 expectedRefund0 = col0 - mintAdded0 - expectedFee0;
            uint256 expectedRefund1 = col1 - mintAdded1 - expectedFee1;
            uint256 gotRefund0 = (weth.balanceOf(realOwner) + realOwner.balance) - owner0Before;
            uint256 gotRefund1 = usdc.balanceOf(realOwner) - owner1Before;
            if (gotRefund0 != expectedRefund0 || gotRefund1 != expectedRefund1) {
                refundViolations++;
            }
        }

        uint256 newId = nextIdBefore;
        // Replace tid in liveTokenIds with newId, archive tid in replacedTokenIds
        liveTokenIds[idx] = newId;
        isReplaced[tid] = true;
        if (inVault) replacedInVault[tid] = true;
        replacedTokenIds.push(tid);
        if (inVault) everInVault[newId] = true;
        rangeChangeCount++;

        // Verify staking-change policy invariants if stake custody actually changed
        if (inVault && target != IVault.StakeTarget.Keep) {
            bool stakedAfter = gm.tokenIdToGauge(newId) != address(0);
            if (stakedAfter != stakedBefore) {
                stakeFlipCount++;
                if (consentBefore == address(0) || consentBefore != vOwner) stakeFlipViolations++;
                if (lastChangeBefore != 0 && block.number < lastChangeBefore + automation.stakeChangeCooldownBlocks()) {
                    stakeFlipViolations++;
                }
                if (stakedBefore && block.number < penaltyEndBefore) stakeFlipViolations++;
            }
        }
    }

    /// 5. Operator runs autoCompound (direct, vault plain, or vault + reward compound + optional stake flip).
    function handler_autoCompound(
        uint256 posSeed,
        bool swap0To1,
        uint256 swapAmt,
        bool force,
        uint256 stakeTargetSeed
    ) external {
        if (liveTokenIds.length == 0) return;
        uint256 tid = liveTokenIds[posSeed % liveTokenIds.length];

        address vOwner = vault.ownerOf(tid);
        bool inVault = vOwner != address(0);
        bool stakedBefore = inVault && gm.tokenIdToGauge(tid) != address(0);
        address consentBefore = inVault ? automation.stakingConsent(tid, address(vault)) : address(0);
        uint256 lastChangeBefore = automation.lastStakeChangeBlock(tid);
        uint256 penaltyEndBefore = stakedBefore ? gm.penaltyWindowEnd(tid) : 0;

        uint64 rewX64 = automation.compoundRewardX64(tid);
        address realOwner = inVault ? vOwner : npm.ownerOf(tid);
        uint256 owner0Before = weth.balanceOf(realOwner) + realOwner.balance;
        uint256 owner1Before = usdc.balanceOf(realOwner);
        npm.clearCallerAccounting(address(automation));

        (,,,,,,,,,, uint128 owed0, uint128 owed1) = npm.positions(tid);
        uint256 maxSwapIn = swap0To1 ? uint256(owed0) : uint256(owed1);
        uint256 boundedSwap = maxSwapIn == 0 ? 0 : bound(swapAmt, 0, maxSwapIn > 5_000 ? 5_000 : maxSwapIn);

        AutoRangeAndCompound.AutoCompoundParams memory acp = AutoRangeAndCompound.AutoCompoundParams({
            tokenId: tid,
            swap0To1: swap0To1,
            amountIn: boundedSwap,
            deadline: block.timestamp + 1 hours
        });

        bool ok;
        (,,,,,,, bool cfgAutoCompound,,,,) = automation.positionConfigs(tid);
        IVault.StakeTarget target = IVault.StakeTarget(stakeTargetSeed % 3);
        vm.startPrank(operator);
        if (!inVault) {
            try automation.autoCompound(acp, force) { ok = true; } catch (bytes memory err) {
                _recordIfUnexpected(err, _isExpectedRangeRevert(_selector(err), false));
            }
        } else if (target == IVault.StakeTarget.Keep) {
            bool allowTransformFail = !cfgAutoCompound || !force;
            try automation.autoCompoundWithVault(acp, address(vault), force) { ok = true; }
            catch (bytes memory err) {
                _recordIfUnexpected(err, _isExpectedRangeRevert(_selector(err), allowTransformFail));
            }
        } else {
            bool changes = stakedBefore != (target == IVault.StakeTarget.Staked);
            bool allowTransformFail = !changes && !cfgAutoCompound;
            IVault.RewardCompoundParams memory rp = IVault.RewardCompoundParams({
                minAeroReward: 0,
                aeroSplitBps: 5000,
                deadline: block.timestamp + 1 hours,
                stakeTarget: target,
                force: true
            });
            try automation.autoCompoundWithVaultAndRewardCompound(acp, address(vault), rp) { ok = true; }
            catch (bytes memory err) {
                _recordIfUnexpected(err, _isExpectedRangeRevert(_selector(err), allowTransformFail));
            }
        }
        vm.stopPrank();

        if (!ok) return;

        // Derive expected protocol fees independently from compounded liquidity amounts and reward tier
        uint256 added0 = npm.lastIncreaseAmount0(address(automation));
        uint256 added1 = npm.lastIncreaseAmount1(address(automation));
        uint256 expectedFee0 = added0 * rewX64 / Q64;
        uint256 expectedFee1 = added1 * rewX64 / Q64;
        trackedProtocolFee0 += expectedFee0;
        trackedProtocolFee1 += expectedFee1;

        // When no swap and no GaugeManager reward compound ran, independently verify exact user refund
        if (acp.amountIn == 0 && !stakedBefore) {
            uint256 col0 = npm.lastCollectAmount0(address(automation));
            uint256 col1 = npm.lastCollectAmount1(address(automation));
            uint256 expectedRefund0 = col0 - added0 - expectedFee0;
            uint256 expectedRefund1 = col1 - added1 - expectedFee1;
            uint256 gotRefund0 = (weth.balanceOf(realOwner) + realOwner.balance) - owner0Before;
            uint256 gotRefund1 = usdc.balanceOf(realOwner) - owner1Before;
            if (gotRefund0 != expectedRefund0 || gotRefund1 != expectedRefund1) {
                refundViolations++;
            }
        }
        autoCompoundCount++;

        if (inVault && target != IVault.StakeTarget.Keep) {
            bool stakedAfter = gm.tokenIdToGauge(tid) != address(0);
            if (stakedAfter != stakedBefore) {
                stakeFlipCount++;
                if (consentBefore == address(0) || consentBefore != vOwner) stakeFlipViolations++;
                if (lastChangeBefore != 0 && block.number < lastChangeBefore + automation.stakeChangeCooldownBlocks()) {
                    stakeFlipViolations++;
                }
                if (stakedBefore && block.number < penaltyEndBefore) stakeFlipViolations++;
            }
        }
    }

    /// 6. Owner exits vault, optionally transfers NFT to a new owner, and re-deposits into V3Vault!
    ///    Exercises stakingConsent suspension on exit and revocation on owner change.
    function handler_exitTransferRedeposit(uint256 posSeed, uint256 newOwnerSeed, bool redeposit) external {
        if (liveTokenIds.length == 0) return;
        uint256 tid = liveTokenIds[posSeed % liveTokenIds.length];
        address vOwner = vault.ownerOf(tid);
        if (vOwner == address(0)) return;

        address newOwner = owners[newOwnerSeed % 3];
        vm.startPrank(vOwner);
        vault.remove(tid, vOwner, "");
        if (newOwner != vOwner) {
            npm.safeTransferFrom(vOwner, newOwner, tid, "");
            ownerSwapCount++;
        }
        vm.stopPrank();

        if (redeposit) {
            vm.startPrank(newOwner);
            npm.safeTransferFrom(newOwner, address(vault), tid, abi.encode(newOwner));
            vault.approveTransform(tid, address(automation), true);
            vm.stopPrank();
        } else {
            vm.prank(newOwner);
            npm.setApprovalForAll(address(automation), true);
        }
    }

    /// 7. Current vault owner toggles stakingConsent.
    function handler_toggleStakingConsent(uint256 posSeed, bool managed) external {
        if (liveTokenIds.length == 0) return;
        uint256 tid = liveTokenIds[posSeed % liveTokenIds.length];
        address vOwner = vault.ownerOf(tid);
        if (vOwner == address(0)) return;

        vm.prank(vOwner);
        automation.configStakingManagement(tid, address(vault), managed);
    }

    /// 8. Admin lowers reward tiers monotonically (and verifies raising reverts!) & updates cooldown.
    function handler_adminLowerRewardsAndCooldown(uint256 rawTotal, uint256 rawSimple, uint256 rawCooldown) external {
        uint64 curTotal = automation.totalRewardX64();
        uint64 curSimple = automation.simpleRewardX64();

        // Attempting to raise either tier MUST revert
        vm.startPrank(admin);
        if (curTotal < type(uint64).max) {
            try automation.setAutoCompoundRewards(curTotal + 1, curSimple) {
                unexpectedSuccesses++;
            } catch {}
        }
        if (curSimple < type(uint64).max) {
            try automation.setAutoCompoundRewards(curTotal, curSimple + 1) {
                unexpectedSuccesses++;
            } catch {}
        }

        uint64 nextTotal = uint64(bound(rawTotal, 0, curTotal));
        uint64 nextSimple = uint64(bound(rawSimple, 0, curSimple));
        automation.setAutoCompoundRewards(nextTotal, nextSimple);
        automation.setStakeChangeCooldown(uint32(bound(rawCooldown, 0, 15)));
        vm.stopPrank();

        if (nextTotal < minObservedTotalRewardX64) minObservedTotalRewardX64 = nextTotal;
        if (nextSimple < minObservedSimpleRewardX64) minObservedSimpleRewardX64 = nextSimple;
    }

    /// 9. Withdrawer collects accumulated protocol fees (resets tracked balances to 0).
    function handler_withdrawProtocolFees() external {
        address[] memory toks = new address[](2);
        toks[0] = address(weth);
        toks[1] = address(usdc);
        vm.prank(withdrawer);
        automation.withdrawBalances(toks, withdrawer);
        trackedProtocolFee0 = 0;
        trackedProtocolFee1 = 0;
    }

    /// 10. Attacker probes unauthorized calls (all must revert).
    function handler_attackerProbes(uint256 posSeed) external {
        if (liveTokenIds.length == 0) return;
        uint256 tid = liveTokenIds[posSeed % liveTokenIds.length];

        AutoRangeAndCompound.AutoCompoundParams memory acp = AutoRangeAndCompound.AutoCompoundParams({
            tokenId: tid,
            swap0To1: true,
            amountIn: 0,
            deadline: block.timestamp + 1 hours
        });
        AutoRangeAndCompound.PositionConfig memory cfg;

        vm.startPrank(attacker);
        try automation.autoCompound(acp, true) { unexpectedSuccesses++; } catch {}
        try automation.autoCompoundForStakeChange(acp, true) { unexpectedSuccesses++; } catch {}
        try automation.autoCompoundWithVault(acp, address(vault), true) { unexpectedSuccesses++; } catch {}
        try automation.configToken(tid, address(vault), cfg, AutoRangeAndCompound.CompoundMode.Simple) {
            unexpectedSuccesses++;
        } catch {}
        try automation.configStakingManagement(tid, address(vault), true) {
            unexpectedSuccesses++;
        } catch {}
        try automation.migrateStakingPolicy(tid, tid + 999) {
            unexpectedSuccesses++;
        } catch {}
        try automation.setAutoCompoundRewards(0, 0) {
            unexpectedSuccesses++;
        } catch {}
        vm.stopPrank();
    }

    /// 11. Advance blocks and timestamps.
    function handler_warpAndRoll(uint256 blocks, uint256 secs) external {
        vm.roll(block.number + bound(blocks, 1, 25));
        vm.warp(block.timestamp + bound(secs, 1, 3600));
    }
}

contract AutoRangeAndCompoundInvariantTest is Test {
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
    AutoRangeAndCompound automation;
    AutoRangeHandler handler;

    address[3] owners = [address(0xA01), address(0xA02), address(0xA03)];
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

        handler = new AutoRangeHandler(
            usdc,
            weth,
            aero,
            mainPool,
            router,
            npm,
            rootSys,
            gauge,
            vault,
            gm,
            automation,
            owners,
            operator,
            withdrawer,
            address(this),
            attacker
        );
        _targets.push(address(handler));
    }

    /// 1. Reward fee tiers are strictly monotonically non-increasing and capped at MAX_REWARD_X64 (10%).
    function invariant_rewardsMonotoneAndCapped() public {
        uint64 curTotal = automation.totalRewardX64();
        uint64 curSimple = automation.simpleRewardX64();
        uint64 maxRew = automation.MAX_REWARD_X64();
        assertLe(curTotal, maxRew, "totalRewardX64 > MAX_REWARD_X64");
        assertLe(curSimple, maxRew, "simpleRewardX64 > MAX_REWARD_X64");
        assertEq(curTotal, handler.minObservedTotalRewardX64(), "totalRewardX64 increased");
        assertEq(curSimple, handler.minObservedSimpleRewardX64(), "simpleRewardX64 increased");

        uint256 n = handler.liveLength();
        for (uint256 i; i < n; ++i) {
            uint256 tid = handler.liveTokenIds(i);
            AutoRangeAndCompound.CompoundMode m = automation.compoundModes(tid);
            uint64 eff = automation.compoundRewardX64(tid);
            assertEq(
                eff,
                m == AutoRangeAndCompound.CompoundMode.Simple ? curSimple : curTotal,
                "compoundRewardX64 mismatch"
            );
        }
    }

    /// 2. Every replaced tokenId has its config cleared, stakingConsent cleared, zero debt, and unstaked from gauge.
    function invariant_replacedTokensCleared() public {
        uint256 n = handler.replacedLength();
        for (uint256 i; i < n; ++i) {
            uint256 oldId = handler.replacedTokenIds(i);
            (,, int32 ltd, int32 utd,,,, bool ac,,,,) = automation.positionConfigs(oldId);
            assertEq(ltd, 0, "replaced lowerTickDelta not cleared");
            assertEq(utd, 0, "replaced upperTickDelta not cleared");
            assertFalse(ac, "replaced autoCompound not cleared");
            if (handler.replacedInVault(oldId)) {
                assertEq(
                    automation.stakingConsent(oldId, address(vault)),
                    address(0),
                    "vault-replaced stakingConsent leaked"
                );
            }
            assertEq(vault.loans(oldId), 0, "replaced token still has debt");
            assertEq(gm.tokenIdToGauge(oldId), address(0), "replaced token still staked");
        }
    }

    /// 3. Operator stake custody flips strictly enforce owner opt-in, cooldown blocks, and gauge penalty window.
    function invariant_stakingConsentAndCooldownStrictlyEnforced() public {
        assertEq(handler.stakeFlipViolations(), 0, "staking custody flip violated consent/cooldown/penalty!");
    }

    /// 4. Exact token conservation: AutoRangeAndCompound holds ONLY independently derived protocol fees,
    ///    and user refunds match exact collected - compounded - protocolFee with zero stranded funds.
    function invariant_tokenConservationOnAutomator() public {
        assertEq(weth.balanceOf(address(automation)), handler.trackedProtocolFee0(), "weth conservation mismatch");
        assertEq(usdc.balanceOf(address(automation)), handler.trackedProtocolFee1(), "usdc conservation mismatch");
        assertEq(handler.refundViolations(), 0, "user refund conservation mismatch");
    }

    /// 5. Vault & GaugeManager custody bijection holds across all live tokens, and transformedTokenId == 0 at rest.
    function invariant_vaultAndGaugeCustodyBijection() public {
        assertEq(vault.transformedTokenId(), 0, "transformedTokenId leaked");
        uint256 n = handler.liveLength();
        for (uint256 i; i < n; ++i) {
            uint256 tid = handler.liveTokenIds(i);
            address vOwner = vault.ownerOf(tid);
            address g = gm.tokenIdToGauge(tid);
            if (g != address(0)) {
                assertTrue(vOwner != address(0), "staked token without vault owner");
                assertEq(npm.ownerOf(tid), g, "staked NFT not in gauge");
            } else if (vOwner != address(0)) {
                assertEq(npm.ownerOf(tid), address(vault), "unstaked vaulted NFT not in vault");
            }
        }
    }

    /// 6. Zero unauthorized attacker calls or invalid reward increases ever succeeded.
    function invariant_unauthorizedCallsBlocked() public {
        assertEq(handler.unexpectedSuccesses(), 0, "unauthorized call or reward increase succeeded");
        assertEq(weth.balanceOf(attacker), 0, "attacker got weth");
        assertEq(usdc.balanceOf(attacker), 0, "attacker got usdc");
    }

    /// 7. No legitimate AutoRangeAndCompound handler ever hit an unexpected revert or Solidity panic.
    function invariant_noUnexpectedReverts() public {
        assertEq(handler.unexpectedReverts(), 0, "unexpected revert in AutoRangeHandler!");
    }

    /// @notice Deterministic known-valid vaulted AutoRangeAndCompound flow verifying range replacement,
    ///         fee autocompounding, and stake custody flip succeed without any swallowed callback failure.
    function test_autoRange_knownValidVaultFlow_succeeds() public {
        // 1. Mint vaulted position with rangeActive=true, autoCompound=true, stakeOptIn=true, initiallyStake=false
        handler.handler_mintAndConfigure(0, true, true, true, false, false, true, false);
        handler.handler_accrueFeesAndRewards(0, 20_000, 20_000, 0);

        // 2. Plain vaulted autocompound (force=true) MUST succeed
        handler.handler_autoCompound(0, true, 0, true, 0); // StakeTarget.Keep
        assertEq(handler.autoCompoundCount(), 1, "plain vaulted autocompound failed");

        // 3. Vaulted autocompound + stake flip (Unstaked -> Staked) MUST succeed
        handler.handler_accrueFeesAndRewards(0, 10_000, 10_000, 0);
        handler.handler_warpAndRoll(20, 600);
        handler.handler_autoCompound(0, true, 0, true, 1); // StakeTarget.Staked
        assertEq(handler.autoCompoundCount(), 2, "stake-flip autocompound failed");
        assertEq(handler.stakeFlipCount(), 1, "stake flip did not occur");

        // 4. Move tick out of range [-600, 600] -> -1800, advance past penalty window, and range-change in vault
        handler.handler_moveTick(0); // tick = -1800
        handler.handler_warpAndRoll(20, 600);
        handler.handler_executeRangeChange(0, 0, 0, false); // StakeTarget.Keep, no swap
        assertEq(handler.rangeChangeCount(), 1, "vaulted range change failed");
        assertEq(handler.unexpectedReverts(), 0, "unexpected revert in known-valid AutoRange flow");
    }
}
