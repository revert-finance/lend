// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "v3-core/interfaces/IUniswapV3Pool.sol";
import "v3-core/libraries/TickMath.sol";
import "v3-periphery/interfaces/INonfungiblePositionManager.sol";

import "aero-lib/AggregatorV3Interface.sol";
import "aero-lend/V3Vault.sol";
import "aero-lend/InterestRateModel.sol";
import "aero-lend/V3Oracle.sol";
import "aero-lend/utils/VaultLib.sol";
import "aero-lend/utils/Swapper.sol";
import "aero-lend/utils/CompoundOutcome.sol";
import "aero-lend/utils/Constants.sol";
import "aero-lend/oracles/StockTwapFeed.sol";

/*//////////////////////////////////////////////////////////////
                           MOCKS
//////////////////////////////////////////////////////////////*/

contract AeroMockERC20 is ERC20 {
    uint8 private immutable _dec;

    constructor(string memory n, string memory s, uint8 d) ERC20(n, s) {
        _dec = d;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amt) external {
        _mint(to, amt);
    }
}

contract AeroMockFeed is AggregatorV3Interface {
    uint8 public immutable override decimals;
    uint80 public rId = 1;
    int256 public ans;
    uint256 public sAt;
    uint256 public uAt;
    uint80 public aInR = 1;

    constructor(uint8 d, int256 a) {
        decimals = d;
        ans = a;
        sAt = block.timestamp;
        uAt = block.timestamp;
    }

    function setData(uint80 _r, int256 _a, uint256 _s, uint256 _u, uint80 _air) external {
        rId = _r;
        ans = _a;
        sAt = _s;
        uAt = _u;
        aInR = _air;
    }

    function latestRoundData() external view override returns (uint80, int256, uint256, uint256, uint80) {
        return (rId, ans, sAt, uAt, aInR);
    }

    function description() external pure returns (string memory) { return "mock"; }
    function version() external pure returns (uint256) { return 1; }
    function getRoundData(uint80) external view returns (uint80, int256, uint256, uint256, uint80) {
        return (rId, ans, sAt, uAt, aInR);
    }
}

contract AeroMockStockPool {
    address public token0;
    address public token1;
    int56 public c0;
    int56 public c1;

    constructor(address t0, address t1) {
        token0 = t0;
        token1 = t1;
    }

    function setCumulatives(int56 _c0, int56 _c1) external {
        c0 = _c0;
        c1 = _c1;
    }

    function observe(uint32[] calldata) external view returns (int56[] memory ticks, uint160[] memory liqs) {
        ticks = new int56[](2);
        ticks[0] = c0;
        ticks[1] = c1;
        liqs = new uint160[](2);
    }
}

contract AeroMockNPM {
    address public factory = address(0xFAC7);
    address public WETH9 = address(0x1111);

    struct Pos {
        address owner;
        address token0;
        address token1;
        uint24 fee;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
    }

    mapping(uint256 => Pos) public pos;
    mapping(uint256 => address) public getApproved;
    uint256 public addCap0 = type(uint256).max;
    uint256 public addCap1 = type(uint256).max;

    function mintPos(uint256 id, address owner_, address t0, address t1) external {
        pos[id] = Pos(owner_, t0, t1, 100, -600, 600, 1000);
    }

    function setAddCaps(uint256 c0, uint256 c1) external {
        addCap0 = c0;
        addCap1 = c1;
    }

    function ownerOf(uint256 id) external view returns (address) {
        return pos[id].owner;
    }

    function approve(address to, uint256 id) external {
        getApproved[id] = to;
    }

    function safeTransferFrom(address from, address to, uint256 id, bytes calldata data) external {
        require(pos[id].owner == from, "not owner");
        pos[id].owner = to;
        getApproved[id] = address(0);
        if (to.code.length > 0) {
            bytes4 ret = IERC721Receiver(to).onERC721Received(msg.sender, from, id, data);
            require(ret == IERC721Receiver.onERC721Received.selector, "bad receiver");
        }
    }

    function safeTransferFrom(address from, address to, uint256 id) external {
        this.safeTransferFrom(from, to, id, "");
    }

    function positions(uint256 id)
        external
        view
        returns (uint96, address, address, address, uint24, int24, int24, uint128, uint256, uint256, uint128, uint128)
    {
        Pos memory p = pos[id];
        return (0, address(0), p.token0, p.token1, p.fee, p.tickLower, p.tickUpper, p.liquidity, 0, 0, 0, 0);
    }

    function increaseLiquidity(INonfungiblePositionManager.IncreaseLiquidityParams calldata params)
        external
        returns (uint128 liq, uint256 a0, uint256 a1)
    {
        Pos memory p = pos[params.tokenId];
        a0 = params.amount0Desired < addCap0 ? params.amount0Desired : addCap0;
        a1 = params.amount1Desired < addCap1 ? params.amount1Desired : addCap1;
        if (a0 > 0) IERC20(p.token0).transferFrom(msg.sender, address(this), a0);
        if (a1 > 0) IERC20(p.token1).transferFrom(msg.sender, address(this), a1);
        pos[params.tokenId].liquidity += 1;
        return (1, a0, a1);
    }
}

contract AeroMockVaultOracle {
    uint256 public val = 1_000_000;
    uint256 public feeVal = 0;

    function setValues(uint256 v, uint256 fv) external {
        val = v;
        feeVal = fv;
    }

    function getValue(uint256, address, bool ignoreFees)
        external
        view
        returns (uint256 value, uint256 feeValue, uint256 price0X96, uint256 price1X96)
    {
        if (ignoreFees) {
            return (val - feeVal, 0, 2 ** 96, 2 ** 96);
        }
        return (val, feeVal, 2 ** 96, 2 ** 96);
    }
}

contract AeroMockSimpleGaugeManager {
    AeroMockNPM public immutable npm;
    mapping(uint256 => address) public tokenIdToGauge;

    constructor(AeroMockNPM _npm) {
        npm = _npm;
    }

    function stakePosition(uint256 tokenId) external {
        npm.safeTransferFrom(msg.sender, address(this), tokenId, "");
        tokenIdToGauge[tokenId] = address(this);
    }

    function unstakeIfStakedCompounding(uint256 tokenId, bool, uint256, uint256, uint256, bool)
        external
        returns (bool wasStaked)
    {
        if (tokenIdToGauge[tokenId] == address(0)) return false;
        delete tokenIdToGauge[tokenId];
        npm.safeTransferFrom(address(this), msg.sender, tokenId, "");
        return true;
    }

    function unstakeIfStaked(uint256 tokenId) external returns (bool) {
        if (tokenIdToGauge[tokenId] == address(0)) return false;
        delete tokenIdToGauge[tokenId];
        npm.safeTransferFrom(address(this), msg.sender, tokenId, "");
        return true;
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return IERC721Receiver.onERC721Received.selector;
    }
}

/*//////////////////////////////////////////////////////////////
                       HARNESS CONTRACTS
//////////////////////////////////////////////////////////////*/

contract AeroSwapperHarness is Swapper {
    constructor(INonfungiblePositionManager _npm) Swapper(_npm, address(0), address(0)) {}

    function exposed_calculateAmountOutMin(
        bool swap0For1,
        uint256 amountIn,
        uint160 sqrtPriceX96,
        uint64 maxPriceDiffX64
    ) external pure returns (uint256) {
        return _calculateAmountOutMin(swap0For1, amountIn, sqrtPriceX96, maxPriceDiffX64);
    }
}

contract AeroOracleHarness is V3Oracle {
    constructor(INonfungiblePositionManager _npm, address _ref, address _seq)
        V3Oracle(_npm, _ref, _seq)
    {}

    function exposed_sumMulDiv(uint256 a, uint256 b, uint256 c, uint256 d, uint256 denom)
        external
        pure
        returns (uint256)
    {
        return _sumMulDiv(a, b, c, d, denom);
    }

    function exposed_getChainlinkPriceX96(address tok) external view returns (uint256) {
        return _getChainlinkPriceX96(tok);
    }
}

contract CompoundOutcomeHarness {
    function exposed_check(uint256 avail, uint256 used) external pure {
        CompoundOutcome.check(avail, used);
    }
}

contract MockUnannouncedTransformer {
    AeroMockNPM public immutable npm;
    V3Vault public immutable vault;

    constructor(AeroMockNPM _npm, V3Vault _vault) {
        npm = _npm;
        vault = _vault;
    }

    function sendUnannounced(uint256 newId) external {
        npm.safeTransferFrom(address(this), address(vault), newId, "");
    }
}

/// @notice Executes `deposit` + `borrow` in ONE atomic EVM transaction so transient storage
///         (`TX_SUPPLY_INFLATION_SHARES_SLOT`) persists between the two calls as on mainnet.
contract FlashDepositBorrowHelper {
    function flashDepositAndBorrow(
        AeroMockERC20 asset,
        V3Vault vault,
        uint256 depositAmt,
        uint256 tokenId,
        uint256 borrowAmt
    ) external {
        asset.approve(address(vault), depositAmt);
        vault.deposit(depositAmt, address(this));
        vault.borrow(tokenId, borrowAmt);
    }
}

/*//////////////////////////////////////////////////////////////
              AERO LEAN 4 DIFFERENTIAL & INVARIANT TESTS
//////////////////////////////////////////////////////////////*/

contract AeroLeanDiffTest is Test {
    uint256 constant Q32 = 2 ** 32;
    uint256 constant Q64 = 2 ** 64;
    uint256 constant Q96 = 2 ** 96;
    string constant LEAN_CLI = "../.lake/build/bin/aero-lend-cli";

    AeroMockNPM npm;
    AeroSwapperHarness swapper;
    AeroOracleHarness oracle;
    CompoundOutcomeHarness outcomeHarness;
    AeroMockERC20 usdc;
    AeroMockERC20 weth;
    AeroMockFeed wethFeed;

    function setUp() public {
        vm.warp(1_700_000_000);
        npm = new AeroMockNPM();
        swapper = new AeroSwapperHarness(INonfungiblePositionManager(address(npm)));
        outcomeHarness = new CompoundOutcomeHarness();
        usdc = new AeroMockERC20("USDC", "USDC", 6);
        weth = new AeroMockERC20("WETH", "WETH", 18);
        wethFeed = new AeroMockFeed(8, 2500e8);
        oracle = new AeroOracleHarness(INonfungiblePositionManager(address(npm)), address(weth), address(0));
        oracle.setTokenConfig(
            address(weth), wethFeed, 3600, IUniswapV3Pool(address(0)), 0, V3Oracle.Mode.CHAINLINK, 0
        );
    }

    /// @notice Differential fuzz: REAL Aero `Swapper._calculateAmountOutMin` vs Lean `aeroCalculateAmountOutMin`
    ///         across BOTH `sqrtPriceX96 <= uint128.max` and `sqrtPriceX96 > uint128.max` branches!
    function testFuzz_aero_diff_swapperCalculateAmountOutMin(
        bool swap0For1,
        uint128 amountInRaw,
        uint160 sqrtPRaw,
        uint64 maxDiff,
        bool forceHighBranch
    ) public {
        uint160 sqrtP = forceHighBranch
            ? uint160(bound(uint256(sqrtPRaw), uint256(type(uint128).max) + 1, TickMath.MAX_SQRT_RATIO))
            : uint160(bound(uint256(sqrtPRaw), TickMath.MIN_SQRT_RATIO, type(uint128).max));
        uint256 amountIn = uint256(amountInRaw);

        string[] memory cmd = new string[](6);
        cmd[0] = LEAN_CLI;
        cmd[1] = "abi-calc-out-min";
        cmd[2] = swap0For1 ? "1" : "0";
        cmd[3] = vm.toString(amountIn);
        cmd[4] = vm.toString(uint256(sqrtP));
        cmd[5] = vm.toString(uint256(maxDiff));
        (uint256 leanOk, uint256 leanOut) = abi.decode(vm.ffi(cmd), (uint256, uint256));

        try swapper.exposed_calculateAmountOutMin(swap0For1, amountIn, sqrtP, maxDiff) returns (uint256 solOut) {
            assertEq(leanOk, 1, "Solidity succeeded where Lean errored");
            assertEq(solOut, leanOut, "Swapper._calculateAmountOutMin mismatch vs Lean");
        } catch {
            assertEq(leanOk, 0, "Solidity reverted where Lean succeeded");
        }
    }

    /// @notice Differential fuzz: REAL Aero `V3Oracle._sumMulDiv` vs Lean `sumMulDivChecked`.
    function testFuzz_aero_diff_v3oracleSumMulDiv(
        uint128 a,
        uint128 b,
        uint128 c,
        uint128 d,
        uint128 denomRaw
    ) public {
        uint256 denom = bound(uint256(denomRaw), 1, type(uint128).max);
        string[] memory cmd = new string[](7);
        cmd[0] = LEAN_CLI;
        cmd[1] = "abi-sum-mul-div";
        cmd[2] = vm.toString(uint256(a));
        cmd[3] = vm.toString(uint256(b));
        cmd[4] = vm.toString(uint256(c));
        cmd[5] = vm.toString(uint256(d));
        cmd[6] = vm.toString(denom);
        (uint256 leanOk, uint256 leanOut) = abi.decode(vm.ffi(cmd), (uint256, uint256));

        try oracle.exposed_sumMulDiv(a, b, c, d, denom) returns (uint256 solOut) {
            assertEq(leanOk, 1, "Solidity succeeded where Lean errored");
            assertEq(solOut, leanOut, "V3Oracle._sumMulDiv mismatch vs Lean");
        } catch {
            assertEq(leanOk, 0, "Solidity reverted where Lean succeeded");
        }
    }

    /// @notice Differential fuzz: REAL Aero `CompoundOutcome.check` vs Lean `compoundOutcomeCheck`.
    function testFuzz_aero_diff_compoundOutcomeCheck(uint128 availRaw, uint128 usedRaw) public {
        uint256 avail = uint256(availRaw);
        uint256 used = bound(uint256(usedRaw), 0, avail);

        string[] memory cmd = new string[](4);
        cmd[0] = LEAN_CLI;
        cmd[1] = "abi-compound-outcome";
        cmd[2] = vm.toString(avail);
        cmd[3] = vm.toString(used);
        uint256 leanOk = abi.decode(vm.ffi(cmd), (uint256));

        try outcomeHarness.exposed_check(avail, used) {
            assertEq(leanOk, 1, "CompoundOutcome passed where Lean rejected");
        } catch {
            assertEq(leanOk, 0, "CompoundOutcome reverted where Lean passed");
        }
    }

    /// @notice Differential fuzz: REAL Aero `VaultLib.handleReserveLiquidation` vs Lean `handleReserveLiquidationAero`.
    function testFuzz_aero_diff_vaultLibHandleReserveLiquidation(
        uint64 rcRaw,
        uint64 resRaw,
        uint64 tsRaw,
        uint64 etsRaw,
        uint96 lrRaw,
        uint64 dminRaw,
        uint64 dleftRaw,
        bool resetToday
    ) public {
        uint256 ts = bound(uint256(tsRaw), 1, 1e15);
        uint256 ets = bound(uint256(etsRaw), 0, ts);
        uint256 lr = bound(uint256(lrRaw), Q96 / 2, Q96 * 4);
        uint256 totalLent = Math.mulDiv(ts, lr, Q96, Math.Rounding.Up);
        uint256 res = uint256(resRaw) % 1e12;
        uint256 rc = bound(uint256(rcRaw), 0, res + totalLent);
        uint256 dmin = uint256(dminRaw) % 1e12;
        uint256 dmax = Q32 / 10;
        uint256 dleft = uint256(dleftRaw) % 1e12;

        VaultLib.ReserveLiquidationInput memory inp = VaultLib.ReserveLiquidationInput({
            reserveCost: rc,
            reserves: res,
            totalSupply: ts,
            effectiveTotalSupply: ets,
            lendExchangeRateX96: lr,
            dailyDebtIncreaseLimitMin: dmin,
            maxDailyDebtIncreaseX32: dmax,
            dailyDebtIncreaseLimitLeft: dleft,
            resetToday: resetToday
        });
        (uint256 sMiss, uint256 sRate, uint256 sLeft) = VaultLib.handleReserveLiquidation(inp);

        string[] memory cmd = new string[](11);
        cmd[0] = LEAN_CLI;
        cmd[1] = "abi-reserve-liq-aero";
        cmd[2] = vm.toString(rc);
        cmd[3] = vm.toString(res);
        cmd[4] = vm.toString(ts);
        cmd[5] = vm.toString(ets);
        cmd[6] = vm.toString(lr);
        cmd[7] = vm.toString(dmin);
        cmd[8] = vm.toString(dmax);
        cmd[9] = vm.toString(dleft);
        cmd[10] = resetToday ? "1" : "0";
        (uint256 lMiss, uint256 lRate, uint256 lLeft) = abi.decode(vm.ffi(cmd), (uint256, uint256, uint256));

        assertEq(sMiss, lMiss, "missing mismatch");
        assertEq(sRate, lRate, "newLendExchangeRateX96 mismatch");
        assertEq(sLeft, lLeft, "newDailyDebtIncreaseLimitLeft mismatch");
        assertLe(sLeft, dleft, "daily debt headroom must never increase on bad debt");
    }

    /// @notice Differential fuzz + exact-tick pinning on REAL unmodified Aero `StockTwapFeed.sol` vs Lean `stockTwapMeanTick`.
    ///         Uses `maxDifferenceBps = 1` and probes the exact 1-wei acceptance boundary `e_hi = q + q / 9999`:
    ///           - `latestRoundData()` with `expected = e_hi` PASSES iff `observed >= q`
    ///           - `latestRoundData()` with `expected = e_hi + 1` REVERTS `PriceDifferenceExceeded` iff `observed <= q`
    ///         Together these pin down `observed == q` to the exact wei, establishing `_meanTick() == int24(leanTick)`
    ///         (including negative fractional deltas where floor division differs from truncation toward zero by 1 tick).
    function testFuzz_aero_diff_stockTwapFeedMeanTickAndGuards(
        int32 tickRaw,
        uint16 periodRaw,
        int16 remRaw
    ) public {
        uint32 period = uint32(bound(uint256(periodRaw), 1, 3600));
        int24 baseTick = int24(int256(bound(uint256(uint32(tickRaw)), 0, 400_000)) - 200_000);
        int56 delta = int56(baseTick) * int56(uint56(period)) + int56(remRaw);

        string[] memory cmd = new string[](4);
        cmd[0] = LEAN_CLI;
        cmd[1] = "abi-stock-twap-tick";
        cmd[2] = vm.toString(int256(delta));
        cmd[3] = vm.toString(uint256(period));
        (uint256 leanOk, int256 leanTick) = abi.decode(vm.ffi(cmd), (uint256, int256));

        AeroMockERC20 stock = new AeroMockERC20("NVDAc", "NVDAc", 8);
        AeroMockStockPool stockPool = new AeroMockStockPool(address(stock), address(usdc));
        stockPool.setCumulatives(0, delta);

        if (leanOk == 1) {
            uint256 q = OracleLibrary.getQuoteAtTick(int24(leanTick), 1e8, address(stock), address(usdc));
            if (q == 0 || q > type(uint128).max) return;
            uint256 eHi = q + q / 9_999;
            int256 ansPass = int256(eHi * 100);
            int256 ansFail = int256((eHi + 1) * 100);

            AeroMockFeed sFeed = new AeroMockFeed(8, ansPass);
            AeroMockFeed uFeed = new AeroMockFeed(8, 1e8);
            uint256 sTime = block.timestamp - 50;
            uint256 uTime = block.timestamp - 10; // fresher USDC must NOT overwrite sTime!
            sFeed.setData(7, ansPass, sTime, sTime, 7);
            uFeed.setData(9, 1e8, uTime, uTime, 9);

            StockTwapFeed stf = new StockTwapFeed(
                sFeed, uFeed, IUniswapV3Pool(address(stockPool)), address(stock), address(usdc),
                600, 600, period, 1
            );
            (uint80 rId, int256 ans,, uint256 uAt,) = stf.latestRoundData();
            assertEq(rId, 7);
            assertEq(ans, ansPass);
            assertEq(uAt, sTime, "StockTwapFeed must preserve original stockFeed updatedAt");

            // One wei above eHi MUST revert with PriceDifferenceExceeded (pins observed == q to the single wei!)
            sFeed.setData(7, ansFail, sTime, sTime, 7);
            vm.expectRevert(StockTwapFeed.PriceDifferenceExceeded.selector);
            stf.latestRoundData();

            // Stale stockFeed reverts even with fresh usdcFeed
            sFeed.setData(7, ansPass, block.timestamp - 601, block.timestamp - 601, 7);
            vm.expectRevert(StockTwapFeed.InvalidRound.selector);
            stf.latestRoundData();
        } else {
            AeroMockFeed sFeed = new AeroMockFeed(8, 1e8);
            AeroMockFeed uFeed = new AeroMockFeed(8, 1e8);
            sFeed.setData(1, 1e8, block.timestamp - 10, block.timestamp - 10, 1);
            uFeed.setData(1, 1e8, block.timestamp - 10, block.timestamp - 10, 1);
            StockTwapFeed stf = new StockTwapFeed(
                sFeed, uFeed, IUniswapV3Pool(address(stockPool)), address(stock), address(usdc),
                600, 600, period, 1
            );
            vm.expectRevert(StockTwapFeed.InvalidRound.selector);
            stf.latestRoundData();
        }
    }

    /// @notice Deterministic check on negative fractional TWAP deltas: verifies `StockTwapFeed._meanTick()`
    ///         uses floor division (toward -infinity) and strictly rejects the truncated-toward-zero tick.
    function test_aero_diff_stockTwapFeed_negativeFractionalFloorVsTruncate() public {
        int56[4] memory deltas = [int56(-1), int56(-59), int56(-61), int56(-119)];
        int24[4] memory expectedFloorTicks = [int24(-1), int24(-1), int24(-2), int24(-2)];
        uint32 period = 60;

        AeroMockERC20 stock = new AeroMockERC20("NVDAc", "NVDAc", 8);
        AeroMockStockPool stockPool = new AeroMockStockPool(address(stock), address(usdc));
        AeroMockFeed sFeed = new AeroMockFeed(8, 1e8);
        AeroMockFeed uFeed = new AeroMockFeed(8, 1e8);
        uFeed.setData(1, 1e8, block.timestamp - 10, block.timestamp - 10, 1);
        StockTwapFeed stf = new StockTwapFeed(
            sFeed, uFeed, IUniswapV3Pool(address(stockPool)), address(stock), address(usdc),
            600, 600, period, 1
        );

        for (uint256 i; i < deltas.length; ++i) {
            stockPool.setCumulatives(0, deltas[i]);

            string[] memory cmd = new string[](4);
            cmd[0] = LEAN_CLI;
            cmd[1] = "abi-stock-twap-tick";
            cmd[2] = vm.toString(int256(deltas[i]));
            cmd[3] = vm.toString(uint256(period));
            (uint256 leanOk, int256 leanTick) = abi.decode(vm.ffi(cmd), (uint256, int256));
            assertEq(leanOk, 1);
            assertEq(leanTick, int256(expectedFloorTicks[i]), "Lean floor tick mismatch");

            uint256 qFloor = OracleLibrary.getQuoteAtTick(expectedFloorTicks[i], 1e8, address(stock), address(usdc));
            uint256 qTrunc = OracleLibrary.getQuoteAtTick(expectedFloorTicks[i] + 1, 1e8, address(stock), address(usdc));
            assertTrue(qFloor != qTrunc, "floor and truncated tick quotes must differ");

            uint256 eHi = qFloor + qFloor / 9_999;
            sFeed.setData(1, int256(eHi * 100), block.timestamp - 10, block.timestamp - 10, 1);
            stf.latestRoundData();

            sFeed.setData(1, int256((eHi + 1) * 100), block.timestamp - 10, block.timestamp - 10, 1);
            vm.expectRevert(StockTwapFeed.PriceDifferenceExceeded.selector);
            stf.latestRoundData();
        }
    }

    /// @notice Verifies `V3Oracle._getChainlinkPriceX96` rejects ALL non-zero sequencer answers.
    function test_aero_v3oracle_sequencerRejectsAllNonZero() public {
        AeroMockFeed seqFeed = new AeroMockFeed(0, 0);
        oracle.setSequencerUptimeFeed(address(seqFeed));

        seqFeed.setData(1, 1, block.timestamp - 700, block.timestamp - 700, 1);
        vm.expectRevert(Constants.SequencerDown.selector);
        oracle.exposed_getChainlinkPriceX96(address(weth));

        seqFeed.setData(1, -1, block.timestamp - 700, block.timestamp - 700, 1);
        vm.expectRevert(Constants.SequencerDown.selector);
        oracle.exposed_getChainlinkPriceX96(address(weth));

        seqFeed.setData(1, 2, block.timestamp - 700, block.timestamp - 700, 1);
        vm.expectRevert(Constants.SequencerDown.selector);
        oracle.exposed_getChainlinkPriceX96(address(weth));

        seqFeed.setData(1, 0, block.timestamp - 601, block.timestamp - 601, 1);
        assertEq(oracle.exposed_getChainlinkPriceX96(address(weth)), 2500 * Q96);
    }

    /// @notice Verifies Aero `V3Vault`:
    ///         1. `TX_SUPPLY_INFLATION_SHARES_SLOT` blocks flash-depositing to inflate CollateralValueLimit.
    ///         2. `withdraw(assets > maxWithdraw)` reverts per ERC-4626.
    ///         3. Epoch-scoped `transformApprovals` expire on `remove()` + re-deposit.
    ///         4. `expectReplacement` rejects unannounced NFTs during `transform()`.
    function test_aero_v3vault_hardeningInvariants() public {
        address lender = address(0x1E1D);
        address borrower = address(0xB040);
        address delegate = address(0xDE1E);

        vm.warp(1 days);
        AeroMockVaultOracle vOracle = new AeroMockVaultOracle();
        InterestRateModel irm = new InterestRateModel(Q64 * 2 / 100, Q64 * 15 / 100, Q64 * 150 / 100, Q64 * 80 / 100);
        V3Vault vault = new V3Vault(
            "Revert Lend Aero", "rlUSDC", address(usdc),
            INonfungiblePositionManager(address(npm)), irm, IV3Oracle(address(vOracle))
        );

        uint32 cfX32 = uint32(Q32 * 80 / 100);
        // Set 50% collateralValueLimitFactorX32 on weth
        vault.setTokenConfig(address(usdc), cfX32, type(uint32).max);
        vault.setTokenConfig(address(weth), cfX32, uint32(Q32 / 2));
        vault.setLimits(0, 10_000_000, 10_000_000, 10_000_000, 10_000_000);

        // 1. Flash-deposit in ONE atomic tx cannot inflate collateralValueLimit!
        FlashDepositBorrowHelper flashHelper = new FlashDepositBorrowHelper();
        usdc.mint(address(flashHelper), 1_000_000);
        npm.mintPos(10, address(flashHelper), address(usdc), address(weth));
        vm.startPrank(address(flashHelper));
        npm.approve(address(vault), 10);
        vault.create(10, address(flashHelper));
        vm.stopPrank();

        vm.expectRevert(VaultLib.CollateralValueLimit.selector);
        flashHelper.flashDepositAndBorrow(usdc, vault, 1_000_000, 10, 100);

        // Now deposit normally as lender in a separate tx
        usdc.mint(lender, 2_000_000);
        vm.startPrank(lender);
        usdc.approve(address(vault), 2_000_000);
        vault.deposit(1_000_000, lender);
        vm.stopPrank();

        npm.mintPos(11, borrower, address(usdc), address(weth));
        vm.startPrank(borrower);
        npm.approve(address(vault), 11);
        vault.create(11, borrower);
        vm.stopPrank();

        // 2. ERC-4626 withdraw(assets > maxWithdraw) now REVERTS (no longer silently clamps!)
        vm.prank(lender);
        vm.expectRevert();
        vault.withdraw(1_500_000, lender, lender);

        // 3. Epoch-scoped transformApprovals expire on remove() + re-deposit!
        vm.startPrank(borrower);
        vault.approveTransform(11, delegate, true);
        assertTrue(vault.transformApprovals(borrower, 11, delegate));
        vault.remove(11, borrower, "");
        assertFalse(vault.transformApprovals(borrower, 11, delegate), "approval expired on remove");
        npm.approve(address(vault), 11);
        vault.create(11, borrower);
        assertFalse(vault.transformApprovals(borrower, 11, delegate), "approval stays expired after re-deposit");
        vm.stopPrank();

        // 4. Unannounced replacement NFT during transform() is REJECTED!
        MockUnannouncedTransformer badTx = new MockUnannouncedTransformer(npm, vault);
        vault.setTransformer(address(badTx), true);
        npm.mintPos(99, address(badTx), address(usdc), address(weth));
        vm.prank(borrower);
        vm.expectRevert(Constants.TransformFailed.selector);
        vault.transform(11, address(badTx), abi.encodeCall(MockUnannouncedTransformer.sendUnannounced, (99)));
    }
}
