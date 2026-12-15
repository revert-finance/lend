// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../../script/DeployPoolsideFactory.s.sol";
import "../../src/interfaces/aerodrome/IAerodromeSlipstreamPool.sol";

/// @dev Stand-in at the immutable 0x AllowanceHolder address to test V3Utils.swap() and V3Utils.execute()
/// against the live deployed custody-fixed Base Aero V3Utils (0x82e55aad...) without expiring API quotes.
contract UpgradeSettlementQuoteExecutor {
    function swap(IERC20 input, IERC20 output, address recipient, uint256 spend, uint256 receiveAmount) external {
        input.transferFrom(msg.sender, address(this), spend);
        output.transfer(recipient, receiveAmount);
    }
}

/// @dev Live Base mainnet fork test validating the replacement PoolsideFactory bound to the
/// custody-fixed Base Aero V3Utils (0x82e55aad...) against the live 2026-11-05 Aero suite.
contract PoolsideFactoryUpgradeForkTest is Test {
    V3Utils constant NEW_UTILS = V3Utils(payable(0x82e55aaD6920E3FB97441772A4D3a22e332D6137));
    V3Vault constant LIVE_VAULT = V3Vault(0x4A315e98D87c049B92e31A677a4DeC63f4eF8F7f);
    GaugeManager constant LIVE_MANAGER = GaugeManager(payable(0xeF1367c2B487233315fE14909A738C7517a41beD));
    AutoRangeAndCompound constant LIVE_AUTOMATION =
        AutoRangeAndCompound(payable(0x3EC2e05000c0cF305AB5664391f888e92f12A23A));
    AutoExit constant LIVE_EXIT = AutoExit(payable(0x14Af659621Ea6B882b966cE07010DaDA722309Cf));
    address constant LIVE_SAFE = 0x45B220860A39f717Dc7daFF4fc08B69CB89d1cc9;
    address constant OLD_FACTORY = 0xA0389a0943E602832F1c2b8a33A3C5672eEf5ea6;
    address constant KEEPER = 0xBb1A1a2773a799D83078ae4d59d9F4B2B6aC50fF;
    address constant ALICE = address(0xA11CE);

    // Live Base Aero WETH / USDC pool registered in GaugeManager.
    IAerodromeSlipstreamPool constant POOL =
        IAerodromeSlipstreamPool(0x4A7af46bC8aBc00048c6c7920a1488DAF568366c);
    IERC20 constant USDC = IERC20(0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913);

    PoolsideFactory factory;
    INonfungiblePositionManager npm;
    IERC20 token0;
    IERC20 token1;
    int24 spacing;
    int24 currentTick;

    function setUp() public {
        vm.createSelectFork(vm.envString("BASE_RPC_URL"), 70419750);
        npm = NEW_UTILS.nonfungiblePositionManager();
        token0 = IERC20(POOL.token0());
        token1 = IERC20(POOL.token1());
        spacing = POOL.tickSpacing();
        (, currentTick,,,,) = POOL.slot0();

        factory = new PoolsideFactory(NEW_UTILS, LIVE_VAULT, LIVE_AUTOMATION, LIVE_EXIT);
    }

    function _alignedTicks() internal view returns (int24 lower, int24 upper) {
        int24 base = (currentTick / spacing) * spacing;
        if (base > currentTick) base -= spacing;
        lower = base - spacing * 5;
        upper = base + spacing * 5;
    }

    function _mintParams(int24 lower, int24 upper, uint256 amt0, uint256 amt1)
        internal
        view
        returns (V3Utils.SwapAndMintParams memory)
    {
        return V3Utils.SwapAndMintParams({
            token0: token0,
            token1: token1,
            fee: uint24(spacing),
            tickLower: lower,
            tickUpper: upper,
            amount0: amt0,
            amount1: amt1,
            recipient: ALICE,
            recipientNFT: ALICE,
            deadline: block.timestamp + 600,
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

    function _exitConfig(int24 lower, int24 upper) internal pure returns (AutoExit.PositionConfig memory) {
        return AutoExit.PositionConfig({
            isActive: true,
            token0Swap: false,
            token1Swap: false,
            token0TriggerTick: lower - 1,
            token1TriggerTick: upper + 1,
            token0SlippageX64: 0,
            token1SlippageX64: 0,
            onlyFees: true,
            maxRewardX64: 0
        });
    }

    function _authorizeFactoryAsSafe() internal {
        vm.prank(LIVE_SAFE);
        LIVE_EXIT.setOperator(address(factory), true);
    }

    function _fundAlice(uint256 wethAmt, uint256 usdcAmt) internal {
        IWETH9 weth = NEW_UTILS.weth();
        vm.deal(ALICE, wethAmt);
        vm.prank(ALICE);
        weth.deposit{value: wethAmt}();
        deal(address(USDC), ALICE, usdcAmt);
    }

    function _createPosition(bool stake, AutoExit.PositionConfig memory cfg)
        internal
        returns (uint256 tokenId, PoolsidePosition holder)
    {
        (int24 lower, int24 upper) = _alignedTicks();
        uint256 wethAmt = 0.1 ether;
        uint256 usdcAmt = 300e6;
        _fundAlice(wethAmt, usdcAmt);

        uint256 amt0 = address(token0) == address(USDC) ? usdcAmt : wethAmt;
        uint256 amt1 = address(token0) == address(USDC) ? wethAmt : usdcAmt;

        vm.startPrank(ALICE);
        token0.approve(address(factory), amt0);
        token1.approve(address(factory), amt1);
        (tokenId, holder) = factory.create(_mintParams(lower, upper, amt0, amt1), cfg, stake);
        vm.stopPrank();
    }

    function testBindingsAndFailClosedBeforeSafeAuthorization() public {
        assertEq(address(factory.utils()), address(NEW_UTILS));
        assertEq(address(factory.vault()), address(LIVE_VAULT));
        assertEq(address(factory.manager()), address(LIVE_MANAGER));
        assertEq(address(factory.automation()), address(LIVE_AUTOMATION));
        assertEq(address(factory.autoExit()), address(LIVE_EXIT));
        assertEq(address(factory.npm()), address(npm));
        assertTrue(LIVE_EXIT.operators(OLD_FACTORY), "old factory must remain authorized");
        assertFalse(LIVE_EXIT.operators(address(factory)), "new factory starts unauthorized");
        assertTrue(LIVE_MANAGER.poolToGauge(address(POOL)) != address(0), "pool gauge must be registered");

        (int24 lower, int24 upper) = _alignedTicks();
        _fundAlice(0.1 ether, 300e6);
        uint256 amt0 = address(token0) == address(USDC) ? 300e6 : 0.1 ether;
        uint256 amt1 = address(token0) == address(USDC) ? 0.1 ether : 300e6;
        vm.startPrank(ALICE);
        token0.approve(address(factory), amt0);
        token1.approve(address(factory), amt1);
        vm.expectRevert(PoolsideFactory.InvalidBinding.selector);
        factory.create(_mintParams(lower, upper, amt0, amt1), _exitConfig(lower, upper), true);
        vm.stopPrank();
    }

    function testCreateStakeAndWithdrawToAssetViaNewV3Utils() public {
        _authorizeFactoryAsSafe();
        assertTrue(LIVE_EXIT.operators(address(factory)));
        assertTrue(LIVE_EXIT.operators(OLD_FACTORY), "authorizing new factory must not revoke old factory");

        (int24 lower, int24 upper) = _alignedTicks();
        (uint256 tokenId, PoolsidePosition holder) = _createPosition(true, _exitConfig(lower, upper));
        assertGt(tokenId, 0);
        assertEq(address(holder.utils()), address(NEW_UTILS));
        assertEq(holder.beneficiary(), ALICE);
        assertEq(factory.activeHolder(tokenId), address(holder));
        assertEq(LIVE_VAULT.ownerOf(tokenId), address(holder));
        assertTrue(LIVE_MANAGER.tokenIdToGauge(tokenId) != address(0), "position should be staked in gauge");

        // Close position to USDC via holder.withdrawToAsset -> NEW_UTILS.execute(tokenId, instructions).
        V3Utils.Instructions memory instructions;
        instructions.deadline = block.timestamp + 600;

        uint256 usdcBefore = USDC.balanceOf(ALICE);
        vm.prank(ALICE);
        uint256 settled = holder.withdrawToAsset(instructions, 0, new PoolsidePosition.SettlementSwap[](0));

        assertEq(factory.activeHolder(tokenId), address(0));
        assertEq(uint8(holder.state()), uint8(PoolsidePosition.State.Closed));
        assertGt(settled, 0);
        assertEq(USDC.balanceOf(ALICE) - usdcBefore, settled);
        assertEq(npm.ownerOf(tokenId), address(holder), "empty NFT stays in holder until claimed");
    }

    function testWithdrawToAssetSettlementSwapThroughNewV3UtilsSwap() public {
        _authorizeFactoryAsSafe();
        (int24 lower, int24 upper) = _alignedTicks();
        (, PoolsidePosition holder) = _createPosition(false, _exitConfig(lower, upper));

        // Install a mock quote executor at NEW_UTILS.zeroxAllowanceHolder() to test V3Utils.swap() settlement.
        address allowanceHolder = NEW_UTILS.zeroxAllowanceHolder();
        vm.etch(allowanceHolder, type(UpgradeSettlementQuoteExecutor).runtimeCode);
        IERC20 weth = IERC20(address(NEW_UTILS.weth()));

        // Seed leftover WETH in holder and USDC liquidity in the mock executor.
        uint256 leftover = 0.01 ether;
        uint256 expectedUsdc = 100e6;
        IWETH9 weth9 = NEW_UTILS.weth();
        vm.deal(address(holder), leftover);
        vm.prank(address(holder));
        weth9.deposit{value: leftover}();
        deal(address(USDC), allowanceHolder, expectedUsdc);

        PoolsidePosition.SettlementSwap[] memory swaps = new PoolsidePosition.SettlementSwap[](1);
        swaps[0] = PoolsidePosition.SettlementSwap({
            tokenIn: weth,
            amountIn: leftover,
            minAmountOut: expectedUsdc,
            deadline: block.timestamp + 600,
            swapData: abi.encodeCall(
                UpgradeSettlementQuoteExecutor.swap,
                (weth, USDC, address(NEW_UTILS), leftover, expectedUsdc)
            )
        });

        V3Utils.Instructions memory instructions;
        instructions.deadline = block.timestamp + 600;

        uint256 usdcBefore = USDC.balanceOf(ALICE);
        vm.prank(ALICE);
        uint256 settled = holder.withdrawToAsset(instructions, 0, swaps);

        assertGe(settled, expectedUsdc);
        assertEq(USDC.balanceOf(ALICE) - usdcBefore, settled);
    }

    function testAutoExitKeeperExecutesAndSettlesThroughNewV3Utils() public {
        _authorizeFactoryAsSafe();
        (int24 lower, int24 upper) = _alignedTicks();
        // Configure an already-triggered AutoExit rule (token0TriggerTick > currentTick).
        AutoExit.PositionConfig memory triggered = _exitConfig(lower, upper);
        triggered.token0TriggerTick = currentTick + spacing;

        (uint256 tokenId, PoolsidePosition holder) = _createPosition(false, triggered);
        assertTrue(LIVE_EXIT.operators(KEEPER), "live keeper must be an AutoExit operator");

        AutoExit.ExecuteParams memory params = AutoExit.ExecuteParams({
            tokenId: tokenId,
            swapData: "",
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            deadline: block.timestamp + 600,
            rewardX64: 0
        });

        uint256 usdcBefore = USDC.balanceOf(ALICE);
        vm.prank(KEEPER);
        factory.executeExit(params, new PoolsidePosition.SettlementSwap[](0));

        assertEq(factory.activeHolder(tokenId), address(0));
        assertEq(uint8(holder.state()), uint8(PoolsidePosition.State.Closed));
        assertGt(USDC.balanceOf(ALICE), usdcBefore);
    }

    function testDirectWithdrawEscapeToWallet() public {
        _authorizeFactoryAsSafe();
        (int24 lower, int24 upper) = _alignedTicks();
        (uint256 tokenId, PoolsidePosition holder) = _createPosition(true, _exitConfig(lower, upper));

        vm.prank(ALICE);
        holder.withdraw();

        assertEq(npm.ownerOf(tokenId), ALICE);
        assertEq(factory.activeHolder(tokenId), address(0));
        assertEq(uint8(holder.state()), uint8(PoolsidePosition.State.Closed));
    }
}
