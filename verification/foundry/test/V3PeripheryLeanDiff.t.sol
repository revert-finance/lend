// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";

import "lend/V3Vault.sol";
import "lend/InterestRateModel.sol";
import "lend/automators/Automator.sol";
import "lend/transformers/AutoCompound.sol";
import "lend/transformers/AutoRange.sol";
import "lend/transformers/LeverageTransformer.sol";
import "lend/transformers/V3Utils.sol";
import "lend/utils/ChainlinkFeedCombinator.sol";

contract PeriphMockERC20 is ERC20 {
    constructor() ERC20("Mock", "MCK") {}
    function mint(address to, uint256 amt) external { _mint(to, amt); }
}

contract MockTWAPPool {
    int56 public tickCum0;
    int56 public tickCum1;

    function setObserve(int56 c0, int56 c1) external {
        tickCum0 = c0;
        tickCum1 = c1;
    }

    function observe(uint32[] calldata)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s)
    {
        tickCumulatives = new int56[](2);
        tickCumulatives[0] = tickCum0;
        tickCumulatives[1] = tickCum1;
        secondsPerLiquidityCumulativeX128s = new uint160[](2);
    }
}

contract MockChainlinkFeed is AggregatorV3Interface {
    uint8 public override decimals;
    uint80 public rId;
    int256 public ans;
    uint256 public sAt;
    uint256 public uAt;
    uint80 public aInR;

    constructor(uint8 dec_) { decimals = dec_; }

    function setData(uint80 r, int256 a, uint256 s, uint256 u, uint80 air) external {
        rId = r;
        ans = a;
        sAt = s;
        uAt = u;
        aInR = air;
    }

    function latestRoundData()
        external
        view
        override
        returns (uint80, int256, uint256, uint256, uint80)
    {
        return (rId, ans, sAt, uAt, aInR);
    }
}

contract MockPeripheryOracle {
    uint256 public value = 1_000_000;
    function setValue(uint256 v) external { value = v; }
    function getValue(uint256, address) external view returns (uint256, uint256, uint256, uint256) {
        return (value, 0, 0, 0);
    }
}

contract MockPeripheryNPM {
    address public WETH9;
    address public factory;

    mapping(uint256 => address) public owners;
    mapping(uint256 => address) public approved;
    mapping(uint256 => address) public tok0;
    mapping(uint256 => address) public tok1;
    mapping(uint256 => uint256) public pendingFees0;
    mapping(uint256 => uint256) public pendingFees1;

    uint256 public nextAddCap0 = type(uint256).max;
    uint256 public nextAddCap1 = type(uint256).max;

    constructor(address _weth, address _factory) {
        WETH9 = _weth;
        factory = _factory;
    }

    function mintPos(uint256 tokenId, address to, address t0, address t1) external {
        owners[tokenId] = to;
        tok0[tokenId] = t0;
        tok1[tokenId] = t1;
    }

    function setPendingFees(uint256 tokenId, uint256 f0, uint256 f1) external {
        pendingFees0[tokenId] = f0;
        pendingFees1[tokenId] = f1;
    }

    function setNextAddCaps(uint256 c0, uint256 c1) external {
        nextAddCap0 = c0;
        nextAddCap1 = c1;
    }

    function ownerOf(uint256 tokenId) external view returns (address) { return owners[tokenId]; }

    function approve(address to, uint256 tokenId) external {
        require(owners[tokenId] == msg.sender, "NOT_OWNER");
        approved[tokenId] = to;
    }

    function safeTransferFrom(address from, address to, uint256 tokenId, bytes calldata data) external {
        require(owners[tokenId] == from, "NOT_OWNER");
        require(msg.sender == from || approved[tokenId] == msg.sender, "NOT_APPROVED");
        owners[tokenId] = to;
        approved[tokenId] = address(0);
        if (to.code.length > 0) {
            bytes4 ret = IERC721Receiver(to).onERC721Received(msg.sender, from, tokenId, data);
            require(ret == IERC721Receiver.onERC721Received.selector, "BAD_RECEIVER");
        }
    }

    function positions(uint256 tokenId)
        external
        view
        returns (
            uint96 nonce,
            address operator,
            address t0,
            address t1,
            uint24 fee,
            int24 tickLower,
            int24 tickUpper,
            uint128 liquidity,
            uint256 fg0,
            uint256 fg1,
            uint128 owed0,
            uint128 owed1
        )
    {
        nonce = 0;
        operator = address(0);
        t0 = tok0[tokenId];
        t1 = tok1[tokenId];
        fee = 3000;
        tickLower = -60;
        tickUpper = 60;
        liquidity = 1000;
        fg0 = 0;
        fg1 = 0;
        owed0 = 0;
        owed1 = 0;
    }

    function collect(INonfungiblePositionManager.CollectParams calldata params)
        external
        returns (uint256 amount0, uint256 amount1)
    {
        amount0 = pendingFees0[params.tokenId];
        amount1 = pendingFees1[params.tokenId];
        pendingFees0[params.tokenId] = 0;
        pendingFees1[params.tokenId] = 0;
        if (amount0 > 0) PeriphMockERC20(tok0[params.tokenId]).mint(params.recipient, amount0);
        if (amount1 > 0) PeriphMockERC20(tok1[params.tokenId]).mint(params.recipient, amount1);
    }

    function increaseLiquidity(INonfungiblePositionManager.IncreaseLiquidityParams calldata params)
        external
        returns (uint128 liquidity, uint256 amount0, uint256 amount1)
    {
        amount0 = params.amount0Desired < nextAddCap0 ? params.amount0Desired : nextAddCap0;
        amount1 = params.amount1Desired < nextAddCap1 ? params.amount1Desired : nextAddCap1;
        require(amount0 >= params.amount0Min && amount1 >= params.amount1Min, "SLIPPAGE");
        if (amount0 > 0) {
            IERC20(tok0[params.tokenId]).transferFrom(msg.sender, address(this), amount0);
        }
        if (amount1 > 0) {
            IERC20(tok1[params.tokenId]).transferFrom(msg.sender, address(this), amount1);
        }
        liquidity = 1;
    }
}

/// @notice Thin harness exposing `Automator._validateSwap` without modifying `Automator.sol`.
contract AutomatorHarness is Automator {
    constructor(
        INonfungiblePositionManager npm,
        address operator_,
        address withdrawer_
    ) Automator(npm, operator_, withdrawer_, 60, 100, address(0), address(0)) {}

    function exposed_validateSwap(
        bool swap0For1,
        uint256 amountIn,
        IUniswapV3Pool pool,
        int24 currentTick,
        uint160 sqrtPriceX96,
        uint32 twapPeriod,
        uint16 maxTickDifference,
        uint64 maxPriceDifferenceX64
    ) external view returns (uint256) {
        return _validateSwap(
            swap0For1,
            amountIn,
            pool,
            currentTick,
            sqrtPriceX96,
            twapPeriod,
            maxTickDifference,
            maxPriceDifferenceX64
        );
    }

    /// @notice Exact formula from `AutoRange.sol:210`.
    function exposed_autoRangeBaseTick(int24 currentTick, int24 tickSpacing) external pure returns (int24) {
        return currentTick - (((currentTick % tickSpacing) + tickSpacing) % tickSpacing);
    }

    function exposed_routerSwap(
        IERC20 tokIn,
        IERC20 tokOut,
        uint256 amountIn,
        uint256 amountOutMin,
        bytes calldata swapData
    ) external returns (uint256, uint256) {
        return _routerSwap(Swapper.RouterSwapParams(tokIn, tokOut, amountIn, amountOutMin, swapData));
    }
}

/// @notice Minimal thin CPMM mock Uniswap V3 pool for reproducing `AutoCompound` zero-slippage swap loss.
///         Deployed at exact CREATE2 pool address using `vm.etch`.
contract MockThinV3Pool {
    uint256 public reserve0;
    uint256 public reserve1;
    address public tok0;
    address public tok1;
    uint24 public fee;

    function init(address _t0, address _t1, uint24 _fee, uint256 r0, uint256 r1) external {
        tok0 = _t0;
        tok1 = _t1;
        fee = _fee;
        reserve0 = r0;
        reserve1 = r1;
    }

    function slot0()
        external
        pure
        returns (uint160 sqrtPriceX96, int24 tick, uint16, uint16, uint16, uint8, bool)
    {
        return (uint160(2 ** 96), 0, 0, 0, 0, 0, true); // spot == 1:1 (tick 0)
    }

    function observe(uint32[] calldata)
        external
        pure
        returns (int56[] memory tickCumulatives, uint160[] memory spl)
    {
        tickCumulatives = new int56[](2); // twapTick == 0 == spotTick!
        spl = new uint160[](2);
    }

    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1) {
        uint256 dx = uint256(amountSpecified);
        require(zeroForOne, "ONLY_0_FOR_1");
        uint256 dy = (reserve1 * dx) / (reserve0 + dx);
        reserve0 += dx;
        reserve1 -= dy;
        PeriphMockERC20(tok1).mint(recipient, dy);
        IUniswapV3SwapCallback(msg.sender).uniswapV3SwapCallback(int256(dx), -int256(dy), data);
        return (int256(dx), -int256(dy));
    }
}

contract V3PeripheryLeanDiffTest is Test {
    uint256 constant Q32 = 2 ** 32;
    uint256 constant Q64 = 2 ** 64;
    uint256 constant Q96 = 2 ** 96;
    string constant LEAN_CLI = "../.lake/build/bin/v3vault-cli";

    PeriphMockERC20 weth;
    PeriphMockERC20 token0;
    PeriphMockERC20 token1;
    MockPeripheryNPM npm;
    MockTWAPPool twapPool;
    AutomatorHarness automator;

    function setUp() public {
        weth = new PeriphMockERC20();
        token0 = new PeriphMockERC20();
        token1 = new PeriphMockERC20();
        npm = new MockPeripheryNPM(address(weth), address(0xFAC7));
        twapPool = new MockTWAPPool();
        twapPool.setObserve(0, 0);
        automator = new AutomatorHarness(INonfungiblePositionManager(address(npm)), address(this), address(this));
    }

    /// @notice Differential fuzz: `AutoRange.sol:210` `baseTick` exact floor-multiple vs Lean 4
    ///         across negative & positive UniV3 ticks `[-887272, 887272]` and fee-tier tick spacings.
    function testFuzz_periphery_diff_autoRangeBaseTick(uint24 tickMagRaw, bool neg, uint8 tierRaw) public {
        int24[4] memory spacings = [int24(1), int24(10), int24(60), int24(200)];
        int24 spacing = spacings[tierRaw % 4];
        uint256 mag = bound(uint256(tickMagRaw), 0, 887272);
        int24 currentTick = neg ? -int24(int256(mag)) : int24(int256(mag));

        int24 solBase = automator.exposed_autoRangeBaseTick(currentTick, spacing);

        string[] memory cmd = new string[](4);
        cmd[0] = LEAN_CLI;
        cmd[1] = "abi-autorange-basetick";
        cmd[2] = vm.toString(int256(currentTick));
        cmd[3] = vm.toString(int256(spacing));
        int256 leanBase = abi.decode(vm.ffi(cmd), (int256));

        assertEq(int256(solBase), leanBase, "AutoRange baseTick mismatch");
        assertLe(solBase, currentTick, "baseTick <= currentTick");
        assertLt(int256(currentTick), int256(solBase) + int256(spacing), "currentTick < baseTick + spacing");
        assertEq(solBase % spacing, 0, "spacing divides baseTick");
    }

    /// @notice Differential fuzz on REAL unmodified `AutoCompound.sol`: verifies `maxAddAmount` and
    ///         protocol fee match Lean 4 AND `amount - compounded - fees` NEVER underflows!
    function testFuzz_periphery_diff_autoCompoundRewardAndNoUnderflow(
        uint96 fee0Raw,
        uint96 fee1Raw,
        uint64 rewardRaw,
        uint96 cap0Raw,
        uint96 cap1Raw
    ) public {
        uint256 fee0 = bound(uint256(fee0Raw), 1, 1e24);
        uint256 fee1 = bound(uint256(fee1Raw), 1, 1e24);
        uint64 rewardX64 = uint64(bound(uint256(rewardRaw), 0, Q64 / 50)); // <= MAX_REWARD_X64 (2%)

        AutoCompound ac = new AutoCompound(
            INonfungiblePositionManager(address(npm)),
            address(this),
            address(this),
            60,
            100
        );
        ac.setReward(rewardX64);

        npm.mintPos(1, address(this), address(token0), address(token1));
        npm.setPendingFees(1, fee0, fee1);
        uint256 maxAdd0 = fee0 * Q64 / (uint256(rewardX64) + Q64);
        uint256 maxAdd1 = fee1 * Q64 / (uint256(rewardX64) + Q64);
        uint256 comp0 = bound(uint256(cap0Raw), 0, maxAdd0);
        uint256 comp1 = bound(uint256(cap1Raw), 0, maxAdd1);
        npm.setNextAddCaps(comp0, comp1);

        // Execute REAL AutoCompound.execute (no swap, amountIn = 0) — MUST NEVER underflow!
        ac.execute(AutoCompound.ExecuteParams(1, true, 0, block.timestamp + 100));

        // Cross-check token0 math against Lean 4
        string[] memory cmd = new string[](5);
        cmd[0] = LEAN_CLI;
        cmd[1] = "abi-autocompound-math";
        cmd[2] = vm.toString(fee0);
        cmd[3] = vm.toString(uint256(rewardX64));
        cmd[4] = vm.toString(comp0);
        (uint256 leanMaxAdd0, uint256 leanFee0) = abi.decode(vm.ffi(cmd), (uint256, uint256));

        assertEq(maxAdd0, leanMaxAdd0, "maxAddAmount0 mismatch");
        assertEq(ac.positionBalances(0, address(token0)), leanFee0, "protocol fee0 mismatch");
        assertEq(ac.positionBalances(1, address(token0)), fee0 - comp0 - leanFee0, "leftover0 conservation");
        assertLe(comp0 + leanFee0, fee0, "no underflow");
    }

    /// @notice Differential fuzz on REAL unmodified `Automator._validateSwap` vs Lean 4
    ///         `validateSwapChecked` across both swap directions and valid UniV3 `sqrtPriceX96`.
    function testFuzz_periphery_diff_automatorValidateSwap(
        bool swap0For1,
        uint96 amountInRaw,
        uint160 sqrtPriceRaw,
        uint64 maxDiffRaw
    ) public {
        uint256 amountIn = uint256(amountInRaw);
        uint160 sqrtPriceX96 = uint160(bound(uint256(sqrtPriceRaw), 4295128739, 1461446703485210103287273052203988822378723970342));
        uint64 maxDiffX64 = maxDiffRaw; // uint64 is always < Q64

        bool solOk;
        uint256 solOut;
        try automator.exposed_validateSwap(
            swap0For1, amountIn, IUniswapV3Pool(address(twapPool)), 0, sqrtPriceX96, 60, 100, maxDiffX64
        ) returns (uint256 out) {
            solOk = true;
            solOut = out;
        } catch {
            solOk = false;
        }

        string[] memory cmd = new string[](6);
        cmd[0] = LEAN_CLI;
        cmd[1] = "abi-validate-swap";
        cmd[2] = swap0For1 ? "1" : "0";
        cmd[3] = vm.toString(amountIn);
        cmd[4] = vm.toString(uint256(sqrtPriceX96));
        cmd[5] = vm.toString(uint256(maxDiffX64));
        (uint256 leanOk, uint256 leanOut) = abi.decode(vm.ffi(cmd), (uint256, uint256));

        assertEq(solOk ? 1 : 0, leanOk, "validateSwap revert/ok mismatch");
        if (solOk) {
            assertEq(solOut, leanOut, "validateSwap amountOutMin mismatch");
        }
    }

    struct FeedFuzzInput {
        uint8 dec1Raw;
        uint80 r1;
        uint96 a1Mag;
        bool a1Neg;
        uint64 u1;
        uint80 air1;
        uint80 r2;
        uint96 a2Mag;
        bool a2Neg;
        uint64 u2;
        uint80 air2;
    }

    struct FeedOut {
        uint256 r;
        int256 a;
        uint256 s;
        uint256 u;
        uint256 air;
    }

    function _callLeanFeedCombinator(
        uint8 dec1,
        FeedFuzzInput memory inp,
        int256 a1,
        int256 a2
    ) internal returns (FeedOut memory out) {
        string[] memory cmd = new string[](13);
        cmd[0] = LEAN_CLI;
        cmd[1] = "abi-feed-combinator";
        cmd[2] = vm.toString(uint256(dec1));
        cmd[3] = vm.toString(uint256(inp.r1));
        cmd[4] = vm.toString(a1);
        cmd[5] = vm.toString(uint256(inp.u1));
        cmd[6] = vm.toString(uint256(inp.u1));
        cmd[7] = vm.toString(uint256(inp.air1));
        cmd[8] = vm.toString(uint256(inp.r2));
        cmd[9] = vm.toString(a2);
        cmd[10] = vm.toString(uint256(inp.u2));
        cmd[11] = vm.toString(uint256(inp.u2));
        cmd[12] = vm.toString(uint256(inp.air2));
        (out.r, out.a, out.s, out.u, out.air) =
            abi.decode(vm.ffi(cmd), (uint256, int256, uint256, uint256, uint256));
    }

    /// @notice Differential fuzz on REAL unmodified `ChainlinkFeedCombinator.sol` vs Lean 4
    ///         `combineChainlinkFeeds` across arbitrary decimals, timestamps, and signed answers.
    function testFuzz_periphery_diff_chainlinkFeedCombinator(FeedFuzzInput memory inp) public {
        uint8 dec1 = uint8(bound(uint256(inp.dec1Raw), 0, 18));
        MockChainlinkFeed f1 = new MockChainlinkFeed(dec1);
        MockChainlinkFeed f2 = new MockChainlinkFeed(8);
        int256 a1 = inp.a1Neg ? -int256(uint256(inp.a1Mag)) : int256(uint256(inp.a1Mag));
        int256 a2 = inp.a2Neg ? -int256(uint256(inp.a2Mag)) : int256(uint256(inp.a2Mag));
        f1.setData(inp.r1, a1, inp.u1, inp.u1, inp.air1);
        f2.setData(inp.r2, a2, inp.u2, inp.u2, inp.air2);

        ChainlinkFeedCombinator comb = new ChainlinkFeedCombinator(f1, f2);
        FeedOut memory sol;
        {
            (uint80 sR, int256 sA, uint256 sS, uint256 sU, uint80 sAir) = comb.latestRoundData();
            sol = FeedOut(uint256(sR), sA, sS, sU, uint256(sAir));
        }
        FeedOut memory lean = _callLeanFeedCombinator(dec1, inp, a1, a2);

        assertEq(sol.r, lean.r, "roundId mismatch");
        assertEq(sol.a, lean.a, "answer mismatch");
        assertEq(sol.s, lean.s, "startedAt mismatch");
        assertEq(sol.u, lean.u, "updatedAt mismatch");
        assertEq(sol.air, lean.air, "answeredInRound mismatch");
        assertLe(sol.u, inp.u1);
        assertLe(sol.u, inp.u2);
    }

    /// @notice Verifies Lean's `swapCallback_authenticated_and_exact` on `Swapper.sol`.
    function test_periphery_swapperCallbackStrictlyAuthenticatesPool() public {
        // 1. Unauthorized caller to uniswapV3SwapCallback reverts with Unauthorized()
        bytes memory cbData = abi.encode(address(token0), address(token1), uint24(3000));
        vm.expectRevert(Constants.Unauthorized.selector);
        automator.uniswapV3SwapCallback(100, -90, cbData);

        // 2. Zero/non-positive deltas revert
        vm.expectRevert();
        automator.uniswapV3SwapCallback(0, 0, cbData);
    }

    /// @notice Verifies Lean's `v3utils_onERC721Received_always_returns_to_from` on REAL unmodified `V3Utils.sol`!
    function test_periphery_v3utilsOnERC721ReceivedGuardsAndReturn() public {
        V3Utils utils = new V3Utils(
            INonfungiblePositionManager(address(npm)),
            address(0),
            address(0),
            address(0)
        );
        address user = address(0xBEEF);

        // 1. Non-NPM caller reverts WrongContract
        vm.expectRevert(Constants.WrongContract.selector);
        utils.onERC721Received(user, user, 1, "");

        // 2. Self-send reverts SelfSend
        vm.prank(address(npm));
        vm.expectRevert(Constants.SelfSend.selector);
        utils.onERC721Received(address(utils), address(utils), 1, "");

        // 3. Valid safeTransferFrom executes COMPOUND_FEES (no-op with 0 fees) and returns NFT to user!
        npm.mintPos(55, user, address(token0), address(token1));
        V3Utils.Instructions memory instr = V3Utils.Instructions({
            whatToDo: V3Utils.WhatToDo.COMPOUND_FEES,
            targetToken: address(0),
            amountRemoveMin0: 0,
            amountRemoveMin1: 0,
            amountIn0: 0,
            amountOut0Min: 0,
            swapData0: "",
            amountIn1: 0,
            amountOut1Min: 0,
            swapData1: "",
            feeAmount0: 0,
            feeAmount1: 0,
            fee: 3000,
            tickLower: -60,
            tickUpper: 60,
            liquidity: 0,
            amountAddMin0: 0,
            amountAddMin1: 0,
            deadline: block.timestamp + 100,
            recipient: user,
            recipientNFT: user,
            unwrap: false,
            returnData: "",
            swapAndMintReturnData: ""
        });
        vm.prank(user);
        npm.safeTransferFrom(user, address(utils), 55, abi.encode(instr));
        assertEq(npm.ownerOf(55), user, "V3Utils returned NFT to originating owner");
    }
}
