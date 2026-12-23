// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import "v3-periphery/interfaces/INonfungiblePositionManager.sol";

import "aero-lend/V3Vault.sol";
import "aero-lend/InterestRateModel.sol";
import "aero-lend/GaugeManager.sol";
import "aero-lend/interfaces/IV3Oracle.sol";
import "aero-lend/interfaces/IVault.sol";
import "aero-lend/interfaces/aero/IAeroGauge.sol";

/*//////////////////////////////////////////////////////////////
       REALISTIC AERODROME SLIPSTREAM + ROOT HANDLER MOCKS
//////////////////////////////////////////////////////////////*/

contract GInvERC20 is ERC20 {
    constructor(string memory n, string memory s) ERC20(n, s) {}
    function mint(address to, uint256 amt) external { _mint(to, amt); }
}

contract GInvFactory {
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

contract GInvPool {
    address public token0;
    address public token1;
    int24 public tickSpacing;
    address public gauge;
    constructor(address t0, address t1, int24 ts) {
        token0 = t0; token1 = t1; tickSpacing = ts;
    }
    function setGauge(address g) external { gauge = g; }
}

contract GInvNPM {
    address public immutable factory;
    address public immutable WETH9;
    struct Pos {
        address owner;
        address token0;
        address token1;
        uint24 fee;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
        uint128 owed0;
        uint128 owed1;
    }
    mapping(uint256 => Pos) public pos;
    mapping(uint256 => address) public getApproved;
    uint256 public nextId = 1;

    constructor(address f, address w) { factory = f; WETH9 = w; }

    function mintPos(address owner_, address t0, address t1, int24 ts, uint128 liq) external returns (uint256 id) {
        id = nextId++;
        pos[id] = Pos(owner_, t0, t1, uint24(ts), -600, 600, liq, 0, 0);
    }

    function addOwedFees(uint256 id, uint128 f0, uint128 f1) external {
        pos[id].owed0 += f0;
        pos[id].owed1 += f1;
    }

    function ownerOf(uint256 id) external view returns (address) { return pos[id].owner; }
    function approve(address to, uint256 id) external { getApproved[id] = to; }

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
        external view
        returns (uint96, address, address, address, uint24, int24, int24, uint128, uint256, uint256, uint128, uint128)
    {
        Pos memory p = pos[id];
        return (0, address(0), p.token0, p.token1, p.fee, p.tickLower, p.tickUpper, p.liquidity, 0, 0, p.owed0, p.owed1);
    }

    function decreaseLiquidity(INonfungiblePositionManager.DecreaseLiquidityParams calldata params)
        external returns (uint256 a0, uint256 a1)
    {
        Pos storage p = pos[params.tokenId];
        require(params.liquidity <= p.liquidity, "liq");
        p.liquidity -= params.liquidity;
        a0 = uint256(params.liquidity);
        a1 = uint256(params.liquidity);
        p.owed0 += uint128(a0);
        p.owed1 += uint128(a1);
    }

    function collect(INonfungiblePositionManager.CollectParams calldata params)
        external returns (uint256 a0, uint256 a1)
    {
        Pos storage p = pos[params.tokenId];
        a0 = params.amount0Max < p.owed0 ? params.amount0Max : p.owed0;
        a1 = params.amount1Max < p.owed1 ? params.amount1Max : p.owed1;
        p.owed0 -= uint128(a0);
        p.owed1 -= uint128(a1);
        if (a0 > 0) GInvERC20(p.token0).mint(params.recipient, a0);
        if (a1 > 0) GInvERC20(p.token1).mint(params.recipient, a1);
    }
}

/// @notice Realistic local root emissions handler matching `AeroRewardDelivery.validate` + `minRedemption` threshold.
contract MockAeroRootSystem {
    GInvERC20 public immutable aero;
    uint256 public immutable minRedemption;
    mapping(address => uint256) public pendingRedeems;

    constructor(GInvERC20 _aero, uint256 _minRedemption) {
        aero = _aero;
        minRedemption = _minRedemption;
    }

    // Satisfy AeroRewardDelivery.validate self-consistent root chain topology
    function LEAF_VOTER() external view returns (address) { return address(this); }
    function EMISSIONS_HANDLER() external view returns (address) { return address(this); }
    function RECEIPT_TOKEN() external pure returns (address) { return address(0x1111); } // != aero -> root mode
    function ORCHESTRATOR() external view returns (address) { return address(this); }
    function adapter() external view returns (address) { return address(this); }
    function ROOT_MESSAGE_ORCHESTRATOR() external view returns (address) { return address(this); }
    function VOTER() external view returns (address) { return address(this); }
    function ROOT_CHAIN_ID() external view returns (uint256) { return block.chainid; }
    function REMOTE_CHAIN_ID() external view returns (uint256) { return block.chainid; }
    function LEAF_MESSAGE_ORCHESTRATOR() external view returns (address) { return address(this); }
    function TOKEN() external view returns (address) { return address(aero); }

    /// @dev Models synchronous local root redemption: if `pending + amount >= minRedemption`,
    ///      redeems ALL `pending + amount` 1:1 into `aero` to `recipient`; otherwise queues into `pendingRedeems`.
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

contract MockAeroGaugeFactory {
    uint256 public minStakeBlocks = 10;
    uint256 public penaltyRate = 500;
    function effectivePenaltyConfig(address) external view returns (uint256, uint256) {
        return (minStakeBlocks, penaltyRate);
    }
}

contract MockAeroGauge {
    GInvNPM public immutable npm;
    address public immutable pool;
    MockAeroRootSystem public immutable rootSys;
    MockAeroGaugeFactory public immutable gFactory;

    mapping(uint256 => address) public staker;
    mapping(uint256 => uint256) public depositBlock;
    mapping(uint256 => uint256) public tokenRewards;
    mapping(address => uint256) public deferredEmissions;
    bool public deferOnWithdraw;

    constructor(GInvNPM _npm, address _pool, MockAeroRootSystem _rootSys, MockAeroGaugeFactory _gf) {
        npm = _npm; pool = _pool; rootSys = _rootSys; gFactory = _gf;
    }

    function nft() external view returns (address) { return address(npm); }
    function voter() external view returns (address) { return address(rootSys); }
    function gaugeFactory() external view returns (address) { return address(gFactory); }

    function setDeferOnWithdraw(bool d) external { deferOnWithdraw = d; }
    function addTokenReward(uint256 tid, uint256 amt) external { tokenRewards[tid] += amt; }

    function deposit(uint256 tid) external {
        npm.safeTransferFrom(msg.sender, address(this), tid, "");
        // Slipstream CLGauge.deposit collects pre-stake NPM fees to msg.sender
        npm.collect(INonfungiblePositionManager.CollectParams(tid, msg.sender, type(uint128).max, type(uint128).max));
        staker[tid] = msg.sender;
        depositBlock[tid] = block.number;
    }

    function withdraw(uint256 tid) external {
        require(staker[tid] == msg.sender, "not staker");
        uint256 rew = tokenRewards[tid];
        tokenRewards[tid] = 0;
        if (rew > 0) {
            if (deferOnWithdraw) {
                deferredEmissions[msg.sender] += rew;
            } else {
                rootSys.deliver(msg.sender, rew);
            }
        }
        delete staker[tid];
        npm.safeTransferFrom(address(this), msg.sender, tid, "");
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
        if (total > 0) {
            rootSys.deliver(recipient, total);
        }
    }

    function earned(address account, uint256[] calldata ids) external view returns (uint256 total) {
        total = deferredEmissions[account];
        for (uint256 i; i < ids.length; ++i) {
            if (staker[ids[i]] == account) total += tokenRewards[ids[i]];
        }
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return IERC721Receiver.onERC721Received.selector;
    }
}

contract GInvOracle {
    GInvNPM public immutable npm;
    uint256 public priceFactor = 1000; // 1000 = 1.0x
    constructor(GInvNPM _npm) { npm = _npm; }
    function setPriceFactor(uint256 pf) external { priceFactor = pf; }

    function getValue(uint256 tid, address, bool ignoreFees)
        external view
        returns (uint256 value, uint256 feeValue, uint256, uint256)
    {
        (,,,,,,, uint128 liq,,, uint128 o0, uint128 o1) = npm.positions(tid);
        uint256 liqVal = uint256(liq) * 2 * priceFactor / 1000;
        feeValue = ignoreFees ? 0 : (uint256(o0) + uint256(o1)) * priceFactor / 1000;
        value = liqVal + feeValue;
        return (value, feeValue, 2 ** 96, 2 ** 96);
    }

    function getLiquidityAndFees(uint256 tid) external view returns (uint128, uint128, uint128) {
        (,,,,,,, uint128 liq,,, uint128 o0, uint128 o1) = npm.positions(tid);
        return (liq, o0, o1);
    }
}

/*//////////////////////////////////////////////////////////////
              ADVERSARIAL STATEFUL INVARIANT HANDLER
//////////////////////////////////////////////////////////////*/

contract AeroGaugeHandler is Test {
    uint256 constant Q32 = 2 ** 32;
    GInvERC20 public immutable usdc;
    GInvERC20 public immutable aero;
    GInvERC20 public immutable weth;
    GInvNPM public immutable npm;
    V3Vault public immutable vault;
    GaugeManager public immutable gm;
    MockAeroGauge public immutable gaugeNonAero; // WETH/USDC
    MockAeroGauge public immutable gaugeWithAero; // AERO/USDC
    MockAeroRootSystem public immutable rootSys;
    GInvOracle public immutable oracle;

    address[4] public actors;
    uint256[] public allTokenIds;

    constructor(
        GInvERC20 _usdc,
        GInvERC20 _aero,
        GInvERC20 _weth,
        GInvNPM _npm,
        V3Vault _vault,
        GaugeManager _gm,
        MockAeroGauge _g1,
        MockAeroGauge _g2,
        MockAeroRootSystem _rootSys,
        GInvOracle _oracle
    ) {
        usdc = _usdc; aero = _aero; weth = _weth; npm = _npm;
        vault = _vault; gm = _gm;
        gaugeNonAero = _g1; gaugeWithAero = _g2;
        rootSys = _rootSys; oracle = _oracle;
        actors = [address(0xA1), address(0xA2), address(0xA3), address(0xA4)];
    }

    function getTokenIdCount() external view returns (uint256) { return allTokenIds.length; }
    function getActor(uint256 i) external view returns (address) { return actors[i]; }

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

    function handler_deposit(uint8 aSeed, uint32 amtRaw) external {
        if (vault.lastLendExchangeRateX96() == 0) return;
        address actor = actors[aSeed % 4];
        uint256 amt = bound(uint256(amtRaw), 100, 100_000);
        usdc.mint(actor, amt);
        vm.startPrank(actor);
        usdc.approve(address(vault), amt);
        try vault.deposit(amt, actor) {} catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(
                err,
                s == Constants.GlobalLendLimit.selector
                    || s == Constants.DailyLendIncreaseLimit.selector
                    || s == Constants.AmountError.selector
            );
        }
        vm.stopPrank();
    }

    function handler_withdraw(uint8 aSeed, uint32 amtRaw) external {
        if (vault.lastLendExchangeRateX96() == 0) return;
        address actor = actors[aSeed % 4];
        uint256 maxW = vault.maxWithdraw(actor);
        if (maxW == 0) return;
        uint256 amt = bound(uint256(amtRaw), 1, maxW);
        vm.prank(actor);
        try vault.withdraw(amt, actor, actor) {} catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(
                err,
                s == Constants.InsufficientLiquidity.selector || s == Constants.AmountError.selector
            );
        }
    }

    function handler_create(uint8 aSeed, bool useAeroPool, uint16 liqRaw) external {
        if (allTokenIds.length >= 16) return;
        address actor = actors[aSeed % 4];
        uint128 liq = uint128(bound(uint256(liqRaw), 500, 20_000));
        uint256 tid = useAeroPool
            ? npm.mintPos(actor, address(aero), address(usdc), 100, liq)
            : npm.mintPos(actor, address(weth), address(usdc), 100, liq);
        vm.startPrank(actor);
        npm.approve(address(vault), tid);
        vault.create(tid, actor);
        vm.stopPrank();
        allTokenIds.push(tid);
    }

    function handler_stake(uint8 tidSeed, uint16 feeRaw) external {
        if (allTokenIds.length == 0) return;
        uint256 tid = allTokenIds[tidSeed % allTokenIds.length];
        address owner = vault.ownerOf(tid);
        if (owner == address(0)) return;
        if (feeRaw % 3 == 0) npm.addOwedFees(tid, uint128(feeRaw % 50), uint128(feeRaw % 50));
        vm.prank(owner);
        try vault.stakePosition(tid) {} catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(
                err,
                s == Constants.InvalidConfig.selector
                    || s == Constants.CollateralFail.selector
                    || s == Constants.NotReady.selector
                    || s == GaugeManager.UnknownGauge.selector
            );
        }
    }

    function handler_unstake(uint8 tidSeed, bool deferMode) external {
        if (allTokenIds.length == 0) return;
        uint256 tid = allTokenIds[tidSeed % allTokenIds.length];
        address owner = vault.ownerOf(tid);
        if (owner == address(0)) return;
        gaugeNonAero.setDeferOnWithdraw(deferMode);
        gaugeWithAero.setDeferOnWithdraw(deferMode);
        vm.prank(owner);
        try vault.unstakePosition(tid) {} catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(err, s == Constants.NotStaked.selector || s == Constants.InvalidConfig.selector);
        }
    }

    function handler_accrueGaugeReward(uint8 tidSeed, uint16 rewRaw) external {
        if (allTokenIds.length == 0) return;
        uint256 tid = allTokenIds[tidSeed % allTokenIds.length];
        address g = gm.tokenIdToGauge(tid);
        if (g == address(0)) return;
        uint256 rew = bound(uint256(rewRaw), 1, 250); // spans below & above minRedemption=100!
        MockAeroGauge(g).addTokenReward(tid, rew);
    }

    function handler_recoverDeferred(bool useAeroGauge) external {
        address g = useAeroGauge ? address(gaugeWithAero) : address(gaugeNonAero);
        try gm.recoverDeferredRewards(g) {} catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(
                err,
                s == GaugeManager.UnknownGauge.selector
                    || s == GaugeManager.NoDeferredClaim.selector
                    || s == Constants.NotReady.selector
            );
        }
    }

    function handler_claimRewards(uint8 tidSeed) external {
        if (allTokenIds.length == 0) return;
        uint256 tid = allTokenIds[tidSeed % allTokenIds.length];
        address owner = vault.ownerOf(tid);
        if (owner == address(0)) return;
        vm.prank(owner);
        try gm.claimRewards(tid, owner) {} catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(
                err,
                s == Constants.NotStaked.selector
                    || s == Constants.NotDepositor.selector
                    || s == Constants.Unauthorized.selector
            );
        }
    }

    function handler_claimDeferred(uint8 aSeed, bool useAeroGauge, uint8 batchSeed) external {
        address actor = actors[aSeed % 4];
        address g = useAeroGauge ? address(gaugeWithAero) : address(gaugeNonAero);
        uint256 curB = gm.currentDeferredBatch(g);
        uint256 b = curB == 0 ? 0 : batchSeed % (curB + 1);
        vm.prank(actor);
        try gm.claimDeferredRewards(g, b, actor) {} catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(
                err,
                s == GaugeManager.NoDeferredClaim.selector
                    || s == GaugeManager.DeferredAccountingMismatch.selector
                    || s == Constants.NotReady.selector
                    || s == GaugeManager.UnknownGauge.selector
            );
        }
    }

    function handler_claimRootDeferred(uint8 aSeed) external {
        address actor = actors[aSeed % 4];
        vm.prank(actor);
        try gm.claimRootDeferredRewards(actor) {} catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(
                err,
                s == GaugeManager.NoDeferredClaim.selector
                    || s == GaugeManager.DeferredAccountingMismatch.selector
                    || s == Constants.InsufficientLiquidity.selector
            );
        }
    }

    /// @notice Adversarial withdrawer constantly sweeping AERO surplus from GaugeManager!
    function handler_sweepSurplus(uint16 donateRaw) external {
        if (donateRaw % 4 == 0 && donateRaw > 0) {
            // Simulate protocol reward dust sitting in GaugeManager
            aero.mint(address(gm), uint256(donateRaw % 80));
        }
        address[] memory toks = new address[](1);
        toks[0] = address(aero);
        try gm.withdrawBalances(toks, address(this)) {} catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(err, s == Constants.Unauthorized.selector);
        }
    }

    function handler_borrow(uint8 tidSeed, uint32 amtRaw) external {
        if (vault.lastLendExchangeRateX96() == 0) return;
        if (allTokenIds.length == 0) return;
        uint256 tid = allTokenIds[tidSeed % allTokenIds.length];
        address owner = vault.ownerOf(tid);
        if (owner == address(0)) return;
        uint256 cash = usdc.balanceOf(address(vault));
        if (cash < 100) return;
        uint256 cap = cash < 10_000 ? cash : 10_000;
        uint256 amt = bound(uint256(amtRaw), 100, cap);
        vm.prank(owner);
        try vault.borrow(tid, amt) {} catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(
                err,
                s == Constants.CollateralFail.selector
                    || s == Constants.CollateralValueLimit.selector
                    || s == VaultLib.CollateralValueLimit.selector
                    || s == Constants.GlobalDebtLimit.selector
                    || s == Constants.DailyDebtIncreaseLimit.selector
                    || s == Constants.InsufficientLiquidity.selector
                    || s == Constants.MinLoanSize.selector
                    || s == Constants.AmountError.selector
            );
        }
    }

    function handler_repay(uint8 tidSeed, uint32 amtRaw) external {
        if (allTokenIds.length == 0) return;
        uint256 tid = allTokenIds[tidSeed % allTokenIds.length];
        (uint256 debt,,,,) = vault.loanInfo(tid);
        if (debt == 0) return;
        uint256 amt = bound(uint256(amtRaw), 1, debt);
        usdc.mint(address(this), amt);
        usdc.approve(address(vault), amt);
        try vault.repay(tid, amt, false) {} catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(
                err,
                s == Constants.NoSharesRepayed.selector
                    || s == Constants.MinLoanSize.selector
                    || s == Constants.AmountError.selector
            );
        }
    }

    function handler_liquidate(uint8 tidSeed, uint16 pfRaw, bool deferMode) external {
        if (vault.lastLendExchangeRateX96() == 0) return;
        if (allTokenIds.length == 0) return;
        uint256 tid = allTokenIds[tidSeed % allTokenIds.length];
        uint256 pf = bound(uint256(pfRaw), 200, 1500);
        oracle.setPriceFactor(pf);
        gaugeNonAero.setDeferOnWithdraw(deferMode);
        gaugeWithAero.setDeferOnWithdraw(deferMode);
        (,,, uint256 liqCost, uint256 liqVal) = vault.loanInfo(tid);
        if (liqVal == 0) return;
        if (liqCost > 0) {
            usdc.mint(address(this), liqCost);
            usdc.approve(address(vault), liqCost);
        }
        try vault.liquidate(IVault.LiquidateParams(tid, 0, 0, address(this), block.timestamp + 100)) {}
        catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(
                err,
                s == Constants.NotLiquidatable.selector
                    || s == Constants.InsufficientLiquidity.selector
                    || s == Constants.CollateralFail.selector
            );
        }
    }

    function handler_remove(uint8 tidSeed) external {
        if (allTokenIds.length == 0) return;
        uint256 tid = allTokenIds[tidSeed % allTokenIds.length];
        address owner = vault.ownerOf(tid);
        if (owner == address(0)) return;
        vm.prank(owner);
        try vault.remove(tid, owner, "") {} catch (bytes memory err) {
            bytes4 s = _selector(err);
            _recordIfUnexpected(err, s == Constants.NeedsRepay.selector || s == Constants.Unauthorized.selector);
        }
    }

    function handler_warpAndRoll(uint16 dtRaw, uint8 blkRaw) external {
        vm.warp(block.timestamp + bound(uint256(dtRaw), 1, 86400));
        vm.roll(block.number + bound(uint256(blkRaw), 1, 20));
    }
}

/*//////////////////////////////////////////////////////////////
              AERO STATEFUL INVARIANT TEST SUITE
//////////////////////////////////////////////////////////////*/

contract AeroGaugeInvariantTest is Test {
    uint256 constant Q32 = 2 ** 32;
    uint256 constant Q64 = 2 ** 64;
    uint256 constant Q96 = 2 ** 96;

    GInvERC20 usdc;
    GInvERC20 aero;
    GInvERC20 weth;
    GInvFactory factory;
    GInvNPM npm;
    GInvPool poolNonAero;
    GInvPool poolWithAero;
    MockAeroRootSystem rootSys;
    MockAeroGaugeFactory gFactory;
    MockAeroGauge gaugeNonAero;
    MockAeroGauge gaugeWithAero;
    GInvOracle oracle;
    InterestRateModel irm;
    V3Vault vault;
    GaugeManager gm;
    AeroGaugeHandler handler;

    address[] internal _targets;

    function targetContracts() public view returns (address[] memory) {
        return _targets;
    }

    function setUp() public {
        vm.warp(10 days);
        vm.roll(100);

        usdc = new GInvERC20("USDC", "USDC");
        aero = new GInvERC20("AERO", "AERO");
        weth = new GInvERC20("WETH", "WETH");
        factory = new GInvFactory();
        npm = new GInvNPM(address(factory), address(weth));

        poolNonAero = new GInvPool(address(weth), address(usdc), 100);
        poolWithAero = new GInvPool(address(aero), address(usdc), 100);
        factory.setPool(address(weth), address(usdc), 100, address(poolNonAero));
        factory.setPool(address(aero), address(usdc), 100, address(poolWithAero));

        rootSys = new MockAeroRootSystem(aero, 100); // minRedemption = 100
        gFactory = new MockAeroGaugeFactory();
        gaugeNonAero = new MockAeroGauge(npm, address(poolNonAero), rootSys, gFactory);
        gaugeWithAero = new MockAeroGauge(npm, address(poolWithAero), rootSys, gFactory);
        poolNonAero.setGauge(address(gaugeNonAero));
        poolWithAero.setGauge(address(gaugeWithAero));

        oracle = new GInvOracle(npm);
        irm = new InterestRateModel(Q64 * 2 / 100, Q64 * 15 / 100, Q64 * 150 / 100, Q64 * 80 / 100);
        vault = new V3Vault(
            "Revert Lend Aero", "rlUSDC", address(usdc),
            INonfungiblePositionManager(address(npm)), irm, IV3Oracle(address(oracle))
        );
        gm = new GaugeManager(
            INonfungiblePositionManager(address(npm)),
            IERC20(address(aero)),
            IVault(address(vault)),
            address(0),
            address(0)
        );
        gm.setGauge(address(poolNonAero), address(gaugeNonAero));
        gm.setGauge(address(poolWithAero), address(gaugeWithAero));
        vault.setGaugeManager(address(gm));

        uint32 cfX32 = uint32(Q32 * 80 / 100);
        vault.setTokenConfig(address(usdc), cfX32, type(uint32).max);
        vault.setTokenConfig(address(weth), cfX32, type(uint32).max);
        vault.setTokenConfig(address(aero), cfX32, type(uint32).max);
        vault.setLimits(100, 100_000_000, 100_000_000, 10_000_000, 10_000_000);
        vault.setReserveFactor(uint32(Q32 / 10)); // 10% reserve factor

        // Initial seed deposit from lender so effectiveTotalSupply > 0 across txs
        usdc.mint(address(0xA1), 500_000);
        vm.startPrank(address(0xA1));
        usdc.approve(address(vault), 500_000);
        vault.deposit(500_000, address(0xA1));
        vm.stopPrank();

        handler = new AeroGaugeHandler(
            usdc, aero, weth, npm, vault, gm, gaugeNonAero, gaugeWithAero, rootSys, oracle
        );
        gm.setWithdrawer(address(handler));
        _targets.push(address(handler));
    }

    /// @notice INVARIANT 1: GaugeManager AERO cash + root pendingRedeems ALWAYS covers reservedRewards!
    function invariant_gaugeManagerRewardBacked() public {
        uint256 bal = aero.balanceOf(address(gm));
        uint256 pend = rootSys.pendingRedeems(address(gm));
        assertGe(bal + pend, gm.reservedRewards(), "GaugeManager reservedRewards underbacked!");
    }

    /// @notice INVARIANT 2: `gm.reservedRewards()` EXACTLY equals sum of all recovered deferredClaims + rootDeferredRewards!
    function invariant_gaugeManagerReservedExact() public {
        uint256 sumClaims;
        address[2] memory gauges = [address(gaugeNonAero), address(gaugeWithAero)];
        for (uint256 gi; gi < 2; ++gi) {
            uint256 curBatch = gm.currentDeferredBatch(gauges[gi]);
            for (uint256 b; b < curBatch; ++b) {
                for (uint256 ai; ai < 4; ++ai) {
                    sumClaims += gm.deferredClaims(gauges[gi], b, handler.getActor(ai));
                }
            }
        }
        for (uint256 ai; ai < 4; ++ai) {
            sumClaims += gm.rootDeferredRewards(handler.getActor(ai));
        }
        assertEq(gm.reservedRewards(), sumClaims, "reservedRewards != sum of user claims!");
    }

    /// @notice INVARIANT 3: NFT custody bijection — staked NFTs sit in their gauge (never stuck in GaugeManager);
    ///         unstaked vaulted NFTs sit in V3Vault!
    function invariant_gaugeManagerCustodyBijection() public {
        uint256 n = handler.getTokenIdCount();
        for (uint256 i; i < n; ++i) {
            uint256 tid = handler.allTokenIds(i);
            address vOwner = vault.ownerOf(tid);
            address g = gm.tokenIdToGauge(tid);
            if (g != address(0)) {
                assertTrue(vOwner != address(0), "staked token must have vault owner");
                assertEq(npm.ownerOf(tid), g, "staked token must be held by gauge");
            } else if (vOwner != address(0)) {
                assertEq(npm.ownerOf(tid), address(vault), "unstaked vaulted token must be held by vault");
            }
        }
    }

    /// @notice INVARIANT 4: Global V3Vault solvency (`balance + debt >= lentDown` and within 1 wei of `lentUp`)
    ///         holds across staked & unstaked lifecycle!
    function invariant_vaultSolvency() public {
        uint256 bal = usdc.balanceOf(address(vault));
        uint256 debt = Math.mulDiv(vault.debtSharesTotal(), vault.lastDebtExchangeRateX96(), Q96, Math.Rounding.Up);
        uint256 lentDown = Math.mulDiv(vault.totalSupply(), vault.lastLendExchangeRateX96(), Q96, Math.Rounding.Down);
        uint256 lentUp = Math.mulDiv(vault.totalSupply(), vault.lastLendExchangeRateX96(), Q96, Math.Rounding.Up);
        assertGe(bal + debt, lentDown, "V3Vault solvency violated (lentDown)!");
        assertGe(bal + debt + 1, lentUp, "V3Vault solvency violated (lentUp)!");
    }

    /// @notice INVARIANT 5: Global debtSharesTotal == sum of individual loan debtShares!
    function invariant_vaultDebtSharesConservation() public {
        uint256 sumShares;
        uint256 n = handler.getTokenIdCount();
        for (uint256 i; i < n; ++i) {
            sumShares += vault.loans(handler.allTokenIds(i));
        }
        assertEq(vault.debtSharesTotal(), sumShares, "debtSharesTotal mismatch!");
    }

    /// @notice INVARIANT 6: Enumerable ownership bijection (`ownedTokens` Nodup & exact match with `ownerOf`).
    function invariant_vaultOwnershipBijection() public {
        uint256 totalEnumerated;
        for (uint256 ai; ai < 4; ++ai) {
            address a = handler.getActor(ai);
            uint256 cnt = vault.loanCount(a);
            totalEnumerated += cnt;
            for (uint256 j; j < cnt; ++j) {
                uint256 tid = vault.loanAtIndex(a, j);
                assertEq(vault.ownerOf(tid), a, "enumerated token owner mismatch");
                for (uint256 k = j + 1; k < cnt; ++k) {
                    assertTrue(vault.loanAtIndex(a, k) != tid, "duplicate tokenId in ownedTokens");
                }
            }
        }
        uint256 activeOwners;
        uint256 n = handler.getTokenIdCount();
        for (uint256 i; i < n; ++i) {
            if (vault.ownerOf(handler.allTokenIds(i)) != address(0)) activeOwners++;
        }
        assertEq(totalEnumerated, activeOwners, "ownedTokens count != active vault positions");
    }

    /// @notice INVARIANT 7: No handler ever hit an unexpected revert or Solidity panic.
    function invariant_noUnexpectedReverts() public {
        assertEq(handler.unexpectedReverts(), 0, "unexpected revert in AeroGaugeHandler!");
    }
}
