// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import "lend/V3Oracle.sol";

contract MockOracleERC20 is ERC20 {
    uint8 private _dec;
    constructor(string memory n, string memory s, uint8 dec_) ERC20(n, s) { _dec = dec_; }
    function decimals() public view override returns (uint8) { return _dec; }
}

contract MockChainlinkFeed is AggregatorV3Interface {
    uint8 public override decimals;
    int256 public answer;
    uint256 public startedAt;
    uint256 public updatedAt;

    constructor(uint8 _dec, int256 _ans) {
        decimals = _dec;
        answer = _ans;
        startedAt = block.timestamp;
        updatedAt = block.timestamp;
    }

    function setAnswer(int256 _ans) external {
        answer = _ans;
        startedAt = block.timestamp;
        updatedAt = block.timestamp;
    }

    function setSequencerData(int256 _ans, uint256 _startedAt) external {
        answer = _ans;
        startedAt = _startedAt;
        updatedAt = _startedAt;
    }

    function latestRoundData()
        external
        view
        override
        returns (uint80, int256, uint256, uint256, uint80)
    {
        return (1, answer, startedAt, updatedAt, 1);
    }
}

contract MockV3PoolForOracle {
    address public token0;
    address public token1;
    int56 public tickCum0;
    int56 public tickCum1;
    uint256 public feeGrowthGlobal0X128;
    uint256 public feeGrowthGlobal1X128;

    struct TickData {
        uint256 fg0;
        uint256 fg1;
    }
    mapping(int24 => TickData) public tickData;

    constructor(address _t0, address _t1) {
        token0 = _t0;
        token1 = _t1;
    }

    function setTickCums(int56 c0, int56 c1) external {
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

    function setFeeGrowth(uint256 g0, uint256 g1, int24 tl, uint256 lo0, uint256 lo1, int24 tu, uint256 uo0, uint256 uo1) external {
        feeGrowthGlobal0X128 = g0;
        feeGrowthGlobal1X128 = g1;
        tickData[tl] = TickData(lo0, lo1);
        tickData[tu] = TickData(uo0, uo1);
    }

    function ticks(int24 tick)
        external
        view
        returns (uint128, int128, uint256 fg0, uint256 fg1, int56, uint160, uint32, bool)
    {
        TickData memory d = tickData[tick];
        fg0 = d.fg0;
        fg1 = d.fg1;
    }
}

contract MockNPMForOracle {
    function factory() external pure returns (address) { return address(0); }
}

contract V3OracleHarness is V3Oracle {
    constructor(
        INonfungiblePositionManager _npm,
        address _refToken,
        address _clRefToken
    ) V3Oracle(_npm, _refToken, _clRefToken) {}

    function exposed_requireMaxDifference(uint256 priceX96, uint256 verifyPriceX96, uint16 maxDiff) external pure {
        _requireMaxDifference(priceX96, verifyPriceX96, maxDiff);
    }

    function exposed_getReferenceTokenPriceX96(address token) external view returns (uint256 priceX96, uint256 clRef) {
        return _getReferenceTokenPriceX96(token, 0);
    }

    function exposed_getReferencePoolPriceX96(IUniswapV3Pool pool, uint32 twapSeconds) external view returns (uint256) {
        return _getReferencePoolPriceX96(pool, twapSeconds);
    }

    function exposed_getFeeGrowthInside(
        IUniswapV3Pool pool,
        int24 tickLower,
        int24 tickUpper,
        int24 tickCurrent,
        uint256 feeGrowthGlobal0X128,
        uint256 feeGrowthGlobal1X128
    ) external view returns (uint256, uint256) {
        return _getFeeGrowthInside(pool, tickLower, tickUpper, tickCurrent, feeGrowthGlobal0X128, feeGrowthGlobal1X128);
    }

    function exposed_getChainlinkPriceX96(address token) external view returns (uint256) {
        return _getChainlinkPriceX96(token);
    }
}

contract V3OracleLeanDiffTest is Test {
    uint256 constant Q96 = 2 ** 96;
    string constant LEAN_CLI = "../.lake/build/bin/v3vault-cli";

    MockNPMForOracle npm;
    MockOracleERC20 weth; // 18 decimals reference token
    MockOracleERC20 usdc; // 6 decimals quote token
    MockChainlinkFeed wethFeed;
    MockChainlinkFeed usdcFeed;
    MockV3PoolForOracle pool;
    V3OracleHarness oracle;

    function setUp() public {
        vm.warp(1_700_000_000);
        npm = new MockNPMForOracle();
        weth = new MockOracleERC20("WETH", "WETH", 18);
        usdc = new MockOracleERC20("USDC", "USDC", 6);
        wethFeed = new MockChainlinkFeed(8, 2500e8); // $2,500
        usdcFeed = new MockChainlinkFeed(8, 1e8);    // $1
        pool = new MockV3PoolForOracle(address(usdc), address(weth));
        oracle = new V3OracleHarness(INonfungiblePositionManager(address(npm)), address(weth), address(0));

        oracle.setTokenConfig(
            address(weth), wethFeed, 3600, IUniswapV3Pool(address(0)), 0, V3Oracle.Mode.CHAINLINK, 0
        );
        oracle.setTokenConfig(
            address(usdc), usdcFeed, 3600, IUniswapV3Pool(address(pool)), 60, V3Oracle.Mode.CHAINLINK, 500
        );
    }

    /// @notice Differential fuzz: V3Oracle._requireMaxDifference vs Lean `requireMaxDifference`.
    function testFuzz_v3oracle_diff_requireMaxDifference(uint128 priceRaw, uint128 verifyRaw, uint16 maxDiff) public {
        uint256 price = uint256(priceRaw);
        uint256 verify = uint256(verifyRaw);

        bool solOk = true;
        try oracle.exposed_requireMaxDifference(price, verify, maxDiff) {
            solOk = true;
        } catch {
            solOk = false;
        }

        string[] memory cmd = new string[](5);
        cmd[0] = LEAN_CLI;
        cmd[1] = "abi-oracle-diff";
        cmd[2] = vm.toString(price);
        cmd[3] = vm.toString(verify);
        cmd[4] = vm.toString(uint256(maxDiff));
        uint256 leanOk = abi.decode(vm.ffi(cmd), (uint256));

        assertEq(solOk, leanOk == 1, "_requireMaxDifference mismatch vs Lean");
    }

    /// @notice Differential fuzz: V3Oracle._getReferencePoolPriceX96 negative-tick TWAP floor rounding
    ///         vs Lean `solidityTwapTick` (proved == mathematical floor division `Int.ediv`).
    function testFuzz_v3oracle_diff_twapNegativeTick(uint32 magRaw, bool neg, uint16 twapRaw) public {
        uint32 twapSecs = uint32(bound(uint256(twapRaw), 1, 3600));
        // Keep resulting tick comfortably within Uniswap V3 TickMath range [-887272, 887272]
        uint256 mag = bound(uint256(magRaw), 0, uint256(twapSecs) * 100_000);
        int56 delta = neg ? -int56(int256(mag)) : int56(int256(mag));

        pool.setTickCums(delta, 0);
        uint256 solPriceX96 = oracle.exposed_getReferencePoolPriceX96(IUniswapV3Pool(address(pool)), twapSecs);

        string[] memory cmd = new string[](4);
        cmd[0] = LEAN_CLI;
        cmd[1] = "abi-oracle-tick";
        cmd[2] = vm.toString(int256(delta));
        cmd[3] = vm.toString(uint256(twapSecs));
        int256 leanTick = abi.decode(vm.ffi(cmd), (int256));

        uint160 expectedSqrt = TickMath.getSqrtRatioAtTick(int24(leanTick));
        uint256 expectedPriceX96 = FullMath.mulDiv(expectedSqrt, expectedSqrt, Q96);
        assertEq(solPriceX96, expectedPriceX96, "TWAP tick/price mismatch vs Lean");
    }

    /// @notice Fuzz-verifies Lean's `feeGrowthInside_inRange_wraparound_exact` on REAL V3Oracle._getFeeGrowthInside
    ///         even across uint256 wraparound!
    function testFuzz_v3oracle_feeGrowthWraparound(
        uint256 global0,
        uint256 lowerOut0,
        uint256 upperOut0,
        uint256 delta0
    ) public {
        int24 tl = -600;
        int24 tu = 600;
        int24 tc = 0; // in-range: tl <= tc < tu

        pool.setFeeGrowth(global0, 0, tl, lowerOut0, 0, tu, upperOut0, 0);
        (uint256 fgBefore,) = oracle.exposed_getFeeGrowthInside(IUniswapV3Pool(address(pool)), tl, tu, tc, global0, 0);

        uint256 globalAfter;
        unchecked {
            globalAfter = global0 + delta0;
        }
        pool.setFeeGrowth(globalAfter, 0, tl, lowerOut0, 0, tu, upperOut0, 0);
        (uint256 fgAfter,) = oracle.exposed_getFeeGrowthInside(IUniswapV3Pool(address(pool)), tl, tu, tc, globalAfter, 0);

        uint256 diff;
        unchecked {
            diff = fgAfter - fgBefore;
        }
        assertEq(diff, delta0, "feeGrowthInside wraparound delta mismatch");
    }

    /// @notice Fuzz-verifies ALL 3 branches of Lean's `OracleDeepProofs` (`tickCurrent < tickLower`,
    ///         `tickLower <= tickCurrent < tickUpper`, `tickCurrent >= tickUpper`) across uint256 wraparound!
    function testFuzz_v3oracle_feeGrowthWraparoundAll3Branches(
        uint256 base0,
        uint256 other0,
        uint256 fgInside0,
        uint8 branchRaw
    ) public {
        int24 tl = -600;
        int24 tu = 600;
        uint8 branch = branchRaw % 3;

        if (branch == 0) {
            // Below range: tickCurrent < tickLower => lowerOut = fgInside + upperOut (mod 2^256)
            uint256 lowerOut;
            unchecked { lowerOut = fgInside0 + other0; }
            pool.setFeeGrowth(base0, 0, tl, lowerOut, 0, tu, other0, 0);
            (uint256 fg,) = oracle.exposed_getFeeGrowthInside(IUniswapV3Pool(address(pool)), tl, tu, -1200, base0, 0);
            assertEq(fg, fgInside0, "below-range wraparound mismatch");
        } else if (branch == 1) {
            // In range: tickLower <= tickCurrent < tickUpper => global = lowerOut + fgInside + upperOut
            uint256 g0;
            unchecked { g0 = base0 + fgInside0 + other0; }
            pool.setFeeGrowth(g0, 0, tl, base0, 0, tu, other0, 0);
            (uint256 fg,) = oracle.exposed_getFeeGrowthInside(IUniswapV3Pool(address(pool)), tl, tu, 0, g0, 0);
            assertEq(fg, fgInside0, "in-range wraparound mismatch");
        } else {
            // Above range: tickCurrent >= tickUpper => upperOut = fgInside + lowerOut (mod 2^256)
            uint256 upperOut;
            unchecked { upperOut = fgInside0 + other0; }
            pool.setFeeGrowth(base0, 0, tl, other0, 0, tu, upperOut, 0);
            (uint256 fg,) = oracle.exposed_getFeeGrowthInside(IUniswapV3Pool(address(pool)), tl, tu, 1200, base0, 0);
            assertEq(fg, fgInside0, "above-range wraparound mismatch");
        }
    }

    /// @notice Verifies `V3Oracle._getChainlinkPriceX96` L2 sequencer down & grace-period guards on `V3Oracle.sol`.
    function test_v3oracle_sequencerChecksEnforced() public {
        MockChainlinkFeed seqFeed = new MockChainlinkFeed(0, 0);
        oracle.setSequencerUptimeFeed(address(seqFeed));

        // 1. Sequencer down (answer == 1) reverts with SequencerDown
        seqFeed.setSequencerData(1, block.timestamp - 7200);
        vm.expectRevert(Constants.SequencerDown.selector);
        oracle.exposed_getChainlinkPriceX96(address(weth));

        // 2. Grace period not over (timeSinceUp <= 600) reverts with SequencerGracePeriodNotOver
        seqFeed.setSequencerData(0, block.timestamp - 600);
        vm.expectRevert(Constants.SequencerGracePeriodNotOver.selector);
        oracle.exposed_getChainlinkPriceX96(address(weth));

        // 3. Valid sequencer up past grace period (601 > 600) returns strictly positive price
        seqFeed.setSequencerData(0, block.timestamp - 601);
        uint256 p = oracle.exposed_getChainlinkPriceX96(address(weth));
        assertEq(p, 2500 * Q96);
    }
}
