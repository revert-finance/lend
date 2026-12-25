// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import "v3-core/interfaces/callback/IUniswapV3SwapCallback.sol";
import "v3-core/libraries/TickMath.sol";
import "v3-core/libraries/FullMath.sol";
import "v3-periphery/interfaces/INonfungiblePositionManager.sol";

import "aero-lend/interfaces/IV3Oracle.sol";
import "aero-lend/utils/Swapper.sol";

interface IPeriphERC20 {
    function balanceOf(address) external view returns (uint256);
    function transferFrom(address, address, uint256) external returns (bool);
    function mint(address to, uint256 amt) external;
    function burn(address from, uint256 amt) external;
}

/// @notice Mintable ERC20 + WETH9 mock for stateful periphery invariant tests.
contract PeriphERC20 is ERC20 {
    constructor(string memory n, string memory s) ERC20(n, s) {}
    function mint(address to, uint256 amt) external { _mint(to, amt); }
    function burn(address from, uint256 amt) external { _burn(from, amt); }
    function deposit() external payable { _mint(msg.sender, msg.value); }
    function withdraw(uint256 amt) external {
        _burn(msg.sender, amt);
        (bool ok,) = msg.sender.call{value: amt}("");
        require(ok, "eth");
    }
    receive() external payable { _mint(msg.sender, msg.value); }
}

/// @notice Realistic Aerodrome Slipstream Factory mock.
contract PeriphFactory {
    mapping(bytes32 => address) public pools;
    function setPool(address t0, address t1, int24 ts, address p) external {
        pools[keccak256(abi.encode(t0, t1, ts))] = p;
        pools[keccak256(abi.encode(t1, t0, ts))] = p;
    }
    function getPool(address t0, address t1, int24 ts) external view returns (address) {
        return pools[keccak256(abi.encode(t0, t1, ts))];
    }
    function getPool(address t0, address t1, uint24 fee) external view returns (address) {
        return pools[keccak256(abi.encode(t0, t1, int24(fee)))];
    }
}

/// @notice Realistic Slipstream Pool supporting slot0, observe (TWAP), and swap() with callback.
contract PeriphPool {
    address public immutable token0;
    address public immutable token1;
    int24 public immutable tickSpacing;
    address public gauge;
    int24 public currentTick;
    int24 public twapTick;
    uint160 public sqrtPriceX96;
    uint256 public feeBps = 5; // 0.05% execution fee (well within 1% slippage tolerance)

    constructor(address t0, address t1, int24 ts, int24 initTick) {
        token0 = t0;
        token1 = t1;
        tickSpacing = ts;
        currentTick = initTick;
        twapTick = initTick;
        sqrtPriceX96 = TickMath.getSqrtRatioAtTick(initTick);
    }

    function setGauge(address g) external { gauge = g; }

    function setTicks(int24 _currentTick, int24 _twapTick) external {
        currentTick = _currentTick;
        twapTick = _twapTick;
        sqrtPriceX96 = TickMath.getSqrtRatioAtTick(_currentTick);
    }

    function slot0()
        external
        view
        returns (uint160, int24, uint16, uint16, uint16, bool)
    {
        return (sqrtPriceX96, currentTick, 0, 1, 1, true);
    }

    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s)
    {
        tickCumulatives = new int56[](secondsAgos.length);
        secondsPerLiquidityCumulativeX128s = new uint160[](secondsAgos.length);
        // secondsAgos[0] = 0, secondsAgos[1] = twapSeconds -> delta = tickCumulatives[0] - tickCumulatives[1]
        if (secondsAgos.length >= 2) {
            uint32 dt = secondsAgos[1] >= secondsAgos[0] ? secondsAgos[1] - secondsAgos[0] : 0;
            tickCumulatives[0] = int56(twapTick) * int56(uint56(dt));
            tickCumulatives[1] = 0;
        }
    }

    function quoteOut(bool zeroForOne, uint256 amountIn) public view returns (uint256) {
        uint256 spot;
        if (sqrtPriceX96 <= type(uint128).max) {
            uint256 ratioX192 = uint256(sqrtPriceX96) * uint256(sqrtPriceX96);
            spot = zeroForOne
                ? FullMath.mulDiv(amountIn, ratioX192, uint256(1) << 192)
                : FullMath.mulDiv(amountIn, uint256(1) << 192, ratioX192);
        } else {
            uint256 ratioX128 = FullMath.mulDiv(sqrtPriceX96, sqrtPriceX96, uint256(1) << 64);
            spot = zeroForOne
                ? FullMath.mulDiv(amountIn, ratioX128, uint256(1) << 128)
                : FullMath.mulDiv(amountIn, uint256(1) << 128, ratioX128);
        }
        return spot * (10_000 - feeBps) / 10_000;
    }

    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1) {
        require(amountSpecified > 0, "exactIn only");
        uint256 amtIn = uint256(amountSpecified);
        uint256 amtOut = quoteOut(zeroForOne, amtIn);
        address tokenIn = zeroForOne ? token0 : token1;
        address tokenOut = zeroForOne ? token1 : token0;

        if (amtOut > 0) {
            IPeriphERC20(tokenOut).mint(recipient, amtOut);
        }
        uint256 balBefore = IPeriphERC20(tokenIn).balanceOf(address(this));
        if (zeroForOne) {
            amount0 = int256(amtIn);
            amount1 = -int256(amtOut);
        } else {
            amount0 = -int256(amtOut);
            amount1 = int256(amtIn);
        }
        IUniswapV3SwapCallback(msg.sender).uniswapV3SwapCallback(amount0, amount1, data);
        require(IPeriphERC20(tokenIn).balanceOf(address(this)) >= balBefore + amtIn, "callback unpaid");
        IPeriphERC20(tokenIn).burn(address(this), amtIn);
    }
}

/// @notice Realistic UniversalRouter mock matching Swapper._routerSwap + PoolsidePosition unspent-input checks.
contract PeriphUniversalRouter {
    struct SwapSpec {
        address pool;
        address tokenIn;
        address tokenOut;
        address recipient;
        bool zeroForOne;
        uint256 rateBps; // 10_000 = 100% of pool quote, < 9900 triggers slippage failure
        bool leaveDust;  // if true, deliberately leaves 1 wei unspent on router (triggers UnspentRouterInput)
    }

    function encodeSwapData(SwapSpec memory spec) external view returns (bytes memory) {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(spec);
        Swapper.UniversalRouterData memory urd = Swapper.UniversalRouterData({
            commands: hex"01",
            inputs: inputs,
            deadline: type(uint256).max
        });
        return abi.encode(address(this), abi.encode(urd));
    }

    function execute(bytes calldata, bytes[] calldata inputs, uint256 deadline) external payable {
        require(block.timestamp <= deadline, "expired");
        SwapSpec memory spec = abi.decode(inputs[0], (SwapSpec));
        uint256 balIn = IPeriphERC20(spec.tokenIn).balanceOf(address(this));
        uint256 spend = spec.leaveDust && balIn > 1 ? balIn - 1 : balIn;
        if (spend > 0) {
            IPeriphERC20(spec.tokenIn).burn(address(this), spend);
        }
        uint256 baseOut = PeriphPool(spec.pool).quoteOut(spec.zeroForOne, spend);
        uint256 amtOut = baseOut * spec.rateBps / 10_000;
        if (amtOut > 0) {
            IPeriphERC20(spec.tokenOut).mint(spec.recipient, amtOut);
        }
    }
}

/// @notice Realistic Aerodrome Slipstream NonfungiblePositionManager mock.
///         Supports Aerodrome mint (0xb5007d1f), increaseLiquidity, decreaseLiquidity, collect, approvals, safeTransferFrom.
contract PeriphNPM {
    address public immutable factory;
    address public immutable WETH9;

    struct Pos {
        address owner;
        address token0;
        address token1;
        uint24 fee; // tickSpacing on Aerodrome
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
        uint128 owed0;
        uint128 owed1;
    }

    mapping(uint256 => Pos) public pos;
    mapping(uint256 => address) public getApproved;
    mapping(address => mapping(address => bool)) public isApprovedForAll;
    uint256 public nextId = 1;

    // Per-caller accounting hooks so invariant handlers derive expected protocol fees & refunds independently
    mapping(address => uint256) public lastMintAmount0;
    mapping(address => uint256) public lastMintAmount1;
    mapping(address => uint256) public lastIncreaseAmount0;
    mapping(address => uint256) public lastIncreaseAmount1;
    mapping(address => uint256) public lastCollectAmount0;
    mapping(address => uint256) public lastCollectAmount1;

    function clearCallerAccounting(address caller) external {
        lastMintAmount0[caller] = 0;
        lastMintAmount1[caller] = 0;
        lastIncreaseAmount0[caller] = 0;
        lastIncreaseAmount1[caller] = 0;
        lastCollectAmount0[caller] = 0;
        lastCollectAmount1[caller] = 0;
    }

    constructor(address f, address w) {
        factory = f;
        WETH9 = w;
    }

    function _isApprovedOrOwner(address spender, uint256 id) internal view returns (bool) {
        address owner = pos[id].owner;
        return spender == owner || getApproved[id] == spender || isApprovedForAll[owner][spender];
    }

    function ownerOf(uint256 id) external view returns (address) {
        address o = pos[id].owner;
        require(o != address(0), "no token");
        return o;
    }

    function approve(address to, uint256 id) external {
        address o = pos[id].owner;
        require(msg.sender == o || isApprovedForAll[o][msg.sender], "not owner");
        getApproved[id] = to;
    }

    function setApprovalForAll(address op, bool approved) external {
        isApprovedForAll[msg.sender][op] = approved;
    }

    function safeTransferFrom(address from, address to, uint256 id, bytes memory data) public {
        require(pos[id].owner == from, "not owner");
        require(_isApprovedOrOwner(msg.sender, id), "not auth");
        pos[id].owner = to;
        getApproved[id] = address(0);
        if (to.code.length > 0) {
            bytes4 ret = IERC721Receiver(to).onERC721Received(msg.sender, from, id, data);
            require(ret == IERC721Receiver.onERC721Received.selector, "bad receiver");
        }
    }

    function safeTransferFrom(address from, address to, uint256 id) external {
        safeTransferFrom(from, to, id, bytes(""));
    }

    function transferFrom(address from, address to, uint256 id) external {
        require(pos[id].owner == from, "not owner");
        require(_isApprovedOrOwner(msg.sender, id), "not auth");
        pos[id].owner = to;
        getApproved[id] = address(0);
    }

    /// @notice Direct test helper to mint without transfers.
    function mintRaw(
        address owner_,
        address t0,
        address t1,
        int24 ts,
        int24 tickLower,
        int24 tickUpper,
        uint128 liq
    ) external returns (uint256 id) {
        id = nextId++;
        pos[id] = Pos(owner_, t0, t1, uint24(ts), tickLower, tickUpper, liq, 0, 0);
    }

    function addOwedFees(uint256 id, uint128 f0, uint128 f1) external {
        pos[id].owed0 += f0;
        pos[id].owed1 += f1;
    }

    /// @notice Aerodrome Slipstream mint (selector 0xb5007d1f).
    ///         Pulls balanced amounts based on position range vs current tick, keeping exact token conservation.
    function mint(Swapper.AerodromeMintParams calldata params)
        external
        returns (uint256 tokenId, uint128 liquidity, uint256 amount0, uint256 amount1)
    {
        require(block.timestamp <= params.deadline, "expired");
        require(params.tickLower < params.tickUpper, "ticks");
        address pool = PeriphFactory(factory).getPool(params.token0, params.token1, params.tickSpacing);
        require(pool != address(0), "no pool");
        int24 tick = PeriphPool(pool).currentTick();

        if (tick < params.tickLower) {
            amount0 = params.amount0Desired;
            amount1 = 0;
            liquidity = uint128(amount0);
        } else if (tick >= params.tickUpper) {
            amount0 = 0;
            amount1 = params.amount1Desired;
            liquidity = uint128(amount1);
        } else {
            // In-range: consume equal amounts up to min(d0, d1) if both > 0, else whichever is > 0
            if (params.amount0Desired > 0 && params.amount1Desired > 0) {
                uint256 used = params.amount0Desired < params.amount1Desired
                    ? params.amount0Desired
                    : params.amount1Desired;
                amount0 = used;
                amount1 = used;
                liquidity = uint128(used);
            } else {
                amount0 = params.amount0Desired;
                amount1 = params.amount1Desired;
                liquidity = uint128(amount0 > 0 ? amount0 : amount1);
            }
        }
        require(liquidity > 0, "zero liq");
        require(amount0 >= params.amount0Min && amount1 >= params.amount1Min, "mint min");

        if (amount0 > 0) {
            IPeriphERC20(params.token0).transferFrom(msg.sender, address(this), amount0);
            IPeriphERC20(params.token0).burn(address(this), amount0);
        }
        if (amount1 > 0) {
            IPeriphERC20(params.token1).transferFrom(msg.sender, address(this), amount1);
            IPeriphERC20(params.token1).burn(address(this), amount1);
        }

        tokenId = nextId++;
        lastMintAmount0[msg.sender] = amount0;
        lastMintAmount1[msg.sender] = amount1;
        pos[tokenId] = Pos(
            params.recipient,
            params.token0,
            params.token1,
            uint24(params.tickSpacing),
            params.tickLower,
            params.tickUpper,
            liquidity,
            0,
            0
        );
    }

    function increaseLiquidity(INonfungiblePositionManager.IncreaseLiquidityParams calldata params)
        external
        returns (uint128 liquidity, uint256 amount0, uint256 amount1)
    {
        require(block.timestamp <= params.deadline, "expired");
        Pos storage p = pos[params.tokenId];
        require(p.owner != address(0), "no pos");
        address pool = PeriphFactory(factory).getPool(p.token0, p.token1, int24(p.fee));
        int24 tick = PeriphPool(pool).currentTick();

        if (tick < p.tickLower) {
            amount0 = params.amount0Desired;
            amount1 = 0;
            liquidity = uint128(amount0);
        } else if (tick >= p.tickUpper) {
            amount0 = 0;
            amount1 = params.amount1Desired;
            liquidity = uint128(amount1);
        } else if (params.amount0Desired > 0 && params.amount1Desired > 0) {
            uint256 used = params.amount0Desired < params.amount1Desired
                ? params.amount0Desired
                : params.amount1Desired;
            amount0 = used;
            amount1 = used;
            liquidity = uint128(used);
        } else {
            amount0 = params.amount0Desired;
            amount1 = params.amount1Desired;
            liquidity = uint128(amount0 > 0 ? amount0 : amount1);
        }
        require(amount0 >= params.amount0Min && amount1 >= params.amount1Min, "inc min");

        if (amount0 > 0) {
            IPeriphERC20(p.token0).transferFrom(msg.sender, address(this), amount0);
            IPeriphERC20(p.token0).burn(address(this), amount0);
        }
        if (amount1 > 0) {
            IPeriphERC20(p.token1).transferFrom(msg.sender, address(this), amount1);
            IPeriphERC20(p.token1).burn(address(this), amount1);
        }
        p.liquidity += liquidity;
        lastIncreaseAmount0[msg.sender] = amount0;
        lastIncreaseAmount1[msg.sender] = amount1;
    }

    function decreaseLiquidity(INonfungiblePositionManager.DecreaseLiquidityParams calldata params)
        external
        returns (uint256 amount0, uint256 amount1)
    {
        require(block.timestamp <= params.deadline, "expired");
        require(_isApprovedOrOwner(msg.sender, params.tokenId), "not auth");
        Pos storage p = pos[params.tokenId];
        require(params.liquidity <= p.liquidity, "liq");
        p.liquidity -= params.liquidity;
        amount0 = uint256(params.liquidity);
        amount1 = uint256(params.liquidity);
        require(amount0 >= params.amount0Min && amount1 >= params.amount1Min, "dec min");
        p.owed0 += uint128(amount0);
        p.owed1 += uint128(amount1);
    }

    function collect(INonfungiblePositionManager.CollectParams calldata params)
        external
        returns (uint256 amount0, uint256 amount1)
    {
        require(_isApprovedOrOwner(msg.sender, params.tokenId), "not auth");
        Pos storage p = pos[params.tokenId];
        amount0 = params.amount0Max < p.owed0 ? params.amount0Max : p.owed0;
        amount1 = params.amount1Max < p.owed1 ? params.amount1Max : p.owed1;
        p.owed0 -= uint128(amount0);
        p.owed1 -= uint128(amount1);
        if (amount0 > 0) IPeriphERC20(p.token0).mint(params.recipient, amount0);
        if (amount1 > 0) IPeriphERC20(p.token1).mint(params.recipient, amount1);
        lastCollectAmount0[msg.sender] = amount0;
        lastCollectAmount1[msg.sender] = amount1;
    }

    function positions(uint256 id)
        external
        view
        returns (uint96, address, address, address, uint24, int24, int24, uint128, uint256, uint256, uint128, uint128)
    {
        Pos memory p = pos[id];
        return (0, address(0), p.token0, p.token1, p.fee, p.tickLower, p.tickUpper, p.liquidity, 0, 0, p.owed0, p.owed1);
    }
}

/// @notice Realistic local root emissions handler matching AeroRewardDelivery.validate + minRedemption.
contract PeriphAeroRootSystem {
    PeriphERC20 public immutable aero;
    uint256 public immutable minRedemption;
    mapping(address => uint256) public pendingRedeems;

    constructor(PeriphERC20 _aero, uint256 _minRedemption) {
        aero = _aero;
        minRedemption = _minRedemption;
    }

    function LEAF_VOTER() external view returns (address) { return address(this); }
    function EMISSIONS_HANDLER() external view returns (address) { return address(this); }
    function RECEIPT_TOKEN() external pure returns (address) { return address(0x1111); }
    function ORCHESTRATOR() external view returns (address) { return address(this); }
    function adapter() external view returns (address) { return address(this); }
    function ROOT_MESSAGE_ORCHESTRATOR() external view returns (address) { return address(this); }
    function VOTER() external view returns (address) { return address(this); }
    function ROOT_CHAIN_ID() external view returns (uint256) { return block.chainid; }
    function REMOTE_CHAIN_ID() external view returns (uint256) { return block.chainid; }
    function LEAF_MESSAGE_ORCHESTRATOR() external view returns (address) { return address(this); }
    function TOKEN() external view returns (address) { return address(aero); }

    function deliver(address recipient, uint256 amount) external {
        if (amount == 0) return;
        uint256 total = pendingRedeems[recipient] + amount;
        if (total >= minRedemption) {
            pendingRedeems[recipient] = 0;
            aero.mint(recipient, total);
        } else {
            pendingRedeems[recipient] = total;
        }
    }
}

contract PeriphAeroGaugeFactory {
    uint256 public minStakeBlocks = 10;
    uint256 public penaltyRate = 500;
    function effectivePenaltyConfig(address) external view returns (uint256, uint256) {
        return (minStakeBlocks, penaltyRate);
    }
}

contract PeriphAeroGauge {
    PeriphNPM public immutable npm;
    address public immutable pool;
    PeriphAeroRootSystem public immutable rootSys;
    PeriphAeroGaugeFactory public immutable gFactory;

    mapping(uint256 => address) public staker;
    mapping(uint256 => uint256) public depositBlock;
    mapping(uint256 => uint256) public tokenRewards;
    mapping(address => uint256) public deferredEmissions;
    bool public deferOnWithdraw;

    constructor(PeriphNPM _npm, address _pool, PeriphAeroRootSystem _rootSys, PeriphAeroGaugeFactory _gf) {
        npm = _npm;
        pool = _pool;
        rootSys = _rootSys;
        gFactory = _gf;
    }

    function nft() external view returns (address) { return address(npm); }
    function voter() external view returns (address) { return address(rootSys); }
    function gaugeFactory() external view returns (address) { return address(gFactory); }
    function setDeferOnWithdraw(bool d) external { deferOnWithdraw = d; }
    function addTokenReward(uint256 tid, uint256 amt) external { tokenRewards[tid] += amt; }

    function deposit(uint256 tid) external {
        npm.transferFrom(msg.sender, address(this), tid);
        staker[tid] = msg.sender;
        depositBlock[tid] = block.number;
    }

    function withdraw(uint256 tid) external {
        require(staker[tid] == msg.sender, "not staker");
        uint256 r = tokenRewards[tid];
        tokenRewards[tid] = 0;
        delete staker[tid];
        delete depositBlock[tid];
        npm.safeTransferFrom(address(this), msg.sender, tid);
        if (r > 0) {
            if (deferOnWithdraw) {
                deferredEmissions[msg.sender] += r;
            } else {
                rootSys.deliver(msg.sender, r);
            }
        }
    }

    function claimEmissions(address account, address recipient, uint256[] calldata ids) external {
        require(account == msg.sender, "auth");
        uint256 total = deferredEmissions[account];
        deferredEmissions[account] = 0;
        for (uint256 i; i < ids.length; ++i) {
            uint256 tid = ids[i];
            if (staker[tid] == account) {
                total += tokenRewards[tid];
                tokenRewards[tid] = 0;
            }
        }
        if (total > 0) rootSys.deliver(recipient, total);
    }

    function earned(address account, uint256[] calldata ids) external view returns (uint256 total) {
        total = deferredEmissions[account];
        for (uint256 i; i < ids.length; ++i) {
            if (staker[ids[i]] == account) total += tokenRewards[ids[i]];
        }
    }

    function rewardToken() external view returns (address) {
        return address(rootSys.aero());
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return IERC721Receiver.onERC721Received.selector;
    }
}

contract PeriphMockOracle is IV3Oracle {
    mapping(uint256 => uint256) public values;
    function setValue(uint256 tid, uint256 v) external { values[tid] = v; }
    function isTokenConfigured(address) external pure override returns (bool) { return true; }
    function getTokenValue(address, uint256 amountIn, address) external pure override returns (uint256) {
        return amountIn;
    }
    function getValue(uint256 tid, address, bool)
        external
        view
        override
        returns (uint256 value, uint256 feeValue, uint256 price0X96, uint256 price1X96)
    {
        uint256 v = values[tid];
        return (v == 0 ? 10_000e6 : v, 0, uint256(1) << 96, uint256(1) << 96);
    }
    function getPositionBreakdown(uint256)
        external
        pure
        override
        returns (address, address, uint24, uint128, uint256, uint256, uint128, uint128)
    {
        return (address(0), address(0), 60, 100_000, 100_000, 100_000, 0, 0);
    }
    function getLiquidityAndFees(uint256) external pure override returns (uint128, uint128, uint128) {
        return (100_000, 0, 0);
    }
}
