// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {TradingBase} from "./TradingBase.t.sol";
import {ProtocolVault} from "../src/core/ProtocolVault.sol";
import {IvFeed} from "../src/core/IvFeed.sol";
import {IIvFeed} from "../src/interfaces/IIvFeed.sol";
import {IClearing} from "../src/interfaces/IClearing.sol";
import {ISeriesRegistry} from "../src/interfaces/ISeriesRegistry.sol";
import {IOracleAdapter} from "../src/interfaces/IOracleAdapter.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {OptionType, Side, Series} from "../src/types/DerstarTypes.sol";
import {SeriesId} from "../src/libraries/SeriesId.sol";

contract ProtocolVaultTest is TradingBase {
    IvFeed internal ivFeed;
    ProtocolVault internal callVault; // BTC calls, WBTC
    ProtocolVault internal putVault; // BTC puts, USDC

    address internal lp = makeAddr("lp");
    address internal lp2 = makeAddr("lp2");

    function _wire() internal override {
        super._wire();
        ivFeed = new IvFeed(admin, keeper);
        callVault = new ProtocolVault(
            "Derstar BTC Call Vault",
            "dsBTCc",
            admin,
            IClearing(address(clr)),
            ISeriesRegistry(address(registry)),
            IOracleAdapter(address(oracle)),
            ivFeed,
            address(wbtc),
            OptionType.Call,
            BTC
        );
        putVault = new ProtocolVault(
            "Derstar Put Vault",
            "dsPUT",
            admin,
            IClearing(address(clr)),
            ISeriesRegistry(address(registry)),
            IOracleAdapter(address(oracle)),
            ivFeed,
            address(usdc),
            OptionType.Put,
            0
        );
        vm.startPrank(admin);
        callVault.setServes(BTC, true);
        putVault.setServes(BTC, true);
        clr.setVault(address(callVault), true);
        clr.setVault(address(putVault), true);
        book.setVaultFor(BTC, uint8(OptionType.Call), address(callVault));
        book.setVaultFor(BTC, uint8(OptionType.Put), address(putVault));
        book.grantRole(book.EXECUTOR_ROLE(), address(callVault));
        book.grantRole(book.EXECUTOR_ROLE(), address(putVault));
        vm.stopPrank();
    }

    function setUp() public override {
        super.setUp();
        _pushVol(500_000);
        _give(lp, wbtc, 10e8);
        _give(lp2, wbtc, 10e8);
        _give(lp, usdc, 1_000_000e6);
        vm.startPrank(lp);
        wbtc.approve(address(callVault), type(uint256).max);
        usdc.approve(address(putVault), type(uint256).max);
        vm.stopPrank();
        vm.prank(lp2);
        wbtc.approve(address(callVault), type(uint256).max);
    }

    function _pushVol(uint32 atm) internal {
        uint64[] memory e = new uint64[](1);
        e[0] = FRI_NOV06;
        IIvFeed.Smile[] memory s = new IIvFeed.Smile[](1);
        s[0] = IIvFeed.Smile(atm, 0, 0, 0);
        vm.prank(keeper);
        ivFeed.push(BTC, e, s);
    }

    function _seedCallVault(uint256 amount) internal {
        vm.prank(lp);
        callVault.requestDeposit(amount);
        callVault.rollEpoch(0);
        vm.prank(lp);
        callVault.claim();
    }

    function _expireAt(int256 price) internal {
        vm.warp(FRI_NOV06 - 1 hours);
        vm.prank(admin);
        btcFeed.pushPrice(price * 1e8);
        vm.warp(FRI_NOV06);
        (uint80 latest,,,,) = btcFeed.latestRoundData();
        oracle.finalize(BTC, FRI_NOV06, latest);
        clr.settleExpiry(BTC, FRI_NOV06);
    }

    // ---------------------------------------------------------------- quotes

    function test_askIsFairPlusSpread() public {
        _seedCallVault(5e8);
        // BS fair at 104k spot, 110k strike, 16.8 days, 50% vol: $2 071.90.
        // 10 lots: 5% spread, utilisation 1% adds ~0: 2 175.50 / 5 -> 436 ticks.
        (uint32 ask, uint64 avail) = callVault.quote(call110, Side.Sell, 10, address(0));
        assertEq(ask, 436);
        assertEq(avail, 10);
        // 200 lots: series utilisation 20%, but they lock 2 of the vault's 5 BTC: 40% adds
        // 2000 * 0.4^2 = 320 bps: 2 241.80 / 5 -> 449 ticks.
        (ask,) = callVault.quote(call110, Side.Sell, 200, address(0));
        assertEq(ask, 449);
        // With only 1 BTC of collateral the same request is capped at 100 lots (util 10%: 436).
    }

    function test_askRisesWithTheShareOfTheVaultInUse() public {
        _seedCallVault(5e8);
        assertEq(callVault.capitalAtRoll(), 5e8);
        // A huge per-series cap: only the whole-vault share can raise the price.
        vm.prank(admin);
        callVault.setRisk(500, 2_000, 1_000_000, 200, 1 hours, 2 hours, 10_000);
        (uint32 before,) = callVault.quote(call110, Side.Sell, 10, address(0));
        assertEq(before, 436); // 10 lots lock 2% of 5 BTC: +0.8 bps
        _buy(alice, call110, 150, 1_000);
        // 160 of 500 lots' worth of collateral in use: 32% adds 2000 * 0.32^2 = 205 bps: 2 217.97 / 5 -> 444.
        (uint32 later,) = callVault.quote(call110, Side.Sell, 10, address(0));
        assertEq(later, 444);
    }

    function test_putAskAndCollateralCap() public {
        vm.prank(lp);
        putVault.requestDeposit(5_000e6);
        putVault.rollEpoch(0);
        _noExpiryCap(putVault);
        // 5 000 USDC backs 5 lots of a 100k put. They lock the whole vault: utilisation 100% adds
        // 20%: fair $2 532.27 * 1.25 / 5 -> 634 ticks.
        (uint32 ask, uint64 avail) = putVault.quote(put100, Side.Sell, 50, address(0));
        assertEq(ask, 634);
        assertEq(avail, 5);
    }

    function test_buyFromVaultWritesAgainstItsCollateral() public {
        _seedCallVault(1e8);
        uint256 cost = 436 * 50_000 * 10;
        uint256 before = usdc.balanceOf(alice);
        assertEq(_buy(alice, call110, 10, 500), 10);

        assertEq(token.balanceOf(alice, call110), 10);
        assertEq(clr.shortOf(address(callVault), call110), 10);
        assertEq(clr.freeBalance(address(callVault), address(wbtc)), 1e8 - 10 * 1e6);
        uint256 paid = before - usdc.balanceOf(alice);
        assertGt(paid, cost); // premium plus taker fee
        assertGt(clr.freeBalance(address(callVault), address(usdc)), cost * 9_000 / 10_000);
        _assertBacked(call110);
    }

    function test_bookBeatsVaultOnlyWhenBetter() public {
        _seedCallVault(1e8);
        _deposit(mm, wbtc, 1e8);
        _ask(mm, call110, 430, 4); // better than the vault's 436
        _ask(mm, call110, 440, 4); // worse
        assertEq(_buy(alice, call110, 10, 500), 10);
        assertEq(clr.shortOf(mm, call110), 4);
        assertEq(clr.shortOf(address(callVault), call110), 6);
    }

    // ---------------------------------------------------------------- resting orders

    function test_fillRestingTakesBidsTheVaultAskReaches() public {
        _seedCallVault(1e8);
        // Alice bids 440, above the vault's ask (436); bob bids 300, below it.
        _deposit(alice, usdc, 100_000e6);
        _deposit(bob, usdc, 100_000e6);
        uint64 aliceOrder = _bid(alice, call110, 440, 6);
        _bid(bob, call110, 300, 5);
        // The vault holds no USDC yet, so it has no bid of its own to take asks with.
        vm.expectRevert();
        callVault.fillResting(call110, Side.Buy, 5);

        // The vault sells into the bid its ask reaches, at the bid's own price; the lower bid waits.
        uint256 vaultUsdc = clr.freeBalance(address(callVault), address(usdc));
        assertEq(callVault.fillResting(call110, Side.Sell, 6), 6);
        assertEq(token.balanceOf(alice, call110), 6);
        assertEq(clr.shortOf(address(callVault), call110), 6);
        assertEq(clr.freeBalance(address(callVault), address(wbtc)), 1e8 - 6 * 1e6);
        assertGt(clr.freeBalance(address(callVault), address(usdc)), vaultUsdc + 440 * 50_000 * 6 * 98 / 100); // premium at the bid price, less the taker fee
        (address maker,,,,) = book.getOrder(aliceOrder);
        assertEq(maker, address(0)); // filled and gone, reserve released
        assertEq(clr.reservedBalance(alice, address(usdc)), 0);
        _assertBacked(call110);

        // Only bob's 300 bid is left: below the ask, so nothing to take.
        vm.expectRevert();
        callVault.fillResting(call110, Side.Sell, 5);
        assertEq(token.balanceOf(bob, call110), 0);
    }

    function test_fillRestingIsCappedByTheVaultQuote() public {
        _seedCallVault(1e8);
        vm.prank(admin);
        callVault.setRisk(500, 2_000, 1_000, 4, 1 hours, 2 hours, 10_000); // at most 4 lots per trade
        _deposit(alice, usdc, 100_000e6);
        uint64 id = _bid(alice, call110, 450, 10);
        assertEq(callVault.fillResting(call110, Side.Sell, 10), 4);
        (,,,, uint64 left) = book.getOrder(id);
        assertEq(left, 6); // the rest keeps resting
        assertEq(token.balanceOf(alice, call110), 4);
    }

    function test_fillRestingNeedsExecutorRole() public {
        _seedCallVault(1e8);
        _deposit(alice, usdc, 100_000e6);
        _bid(alice, call110, 450, 2);
        vm.startPrank(admin);
        book.revokeRole(book.EXECUTOR_ROLE(), address(callVault));
        vm.stopPrank();
        vm.expectRevert();
        callVault.fillResting(call110, Side.Sell, 2);
    }

    function test_callVaultBidIsBoundByUsdcItEarned() public {
        _seedCallVault(1e8);
        _buy(alice, call110, 10, 500);
        (uint32 bid, uint64 avail) = callVault.quote(call110, Side.Buy, 50, address(0));
        assertEq(bid, 393); // 2 071.90 * 0.95 / 5
        assertEq(avail, 10);

        // Alice sells 25 back: the vault's only USDC is the premium it took, enough for 10.
        assertEq(_sell(alice, call110, 25, 300), 10);
        assertEq(clr.shortOf(address(callVault), call110), 0);
        assertEq(clr.shortOf(alice, call110), 0); // she delivered her tokens, wrote nothing
        assertEq(token.balanceOf(alice, call110), 0);
        (, avail) = callVault.quote(call110, Side.Buy, 1, address(0));
        assertEq(avail, 0);
        assertEq(clr.freeBalance(address(callVault), address(wbtc)), 1e8);
        _assertBacked(call110);
    }

    function test_donatedUsdcLetsCallVaultBidAndCountsInNav() public {
        _seedCallVault(1e8);
        (, uint64 avail) = callVault.quote(call110, Side.Buy, 1, address(0));
        assertEq(avail, 0);
        uint256 navBefore = callVault.navUsd();

        _give(admin, usdc, 10_000e6);
        vm.startPrank(admin);
        usdc.approve(address(callVault), 10_000e6);
        callVault.donateUsdc(10_000e6);
        vm.stopPrank();
        assertEq(clr.freeBalance(address(callVault), address(usdc)), 10_000e6);
        assertEq(callVault.navUsd(), navBefore + 10_000e18);
        (uint32 bid, uint64 avail2) = callVault.quote(call110, Side.Buy, 1_000, address(0));
        assertGt(bid, 0);
        assertGt(avail2, 0);
    }

    /// A cheap option: fee and settlement reserve are a large share of the premium. The vault must
    /// size its bid on what Clearing really debits, or a taker's sell would revert instead of filling.
    function test_callVaultBidCountsFeeAndReserveOnCheapOptions() public {
        vm.warp(block.timestamp + 16 minutes); // let the 50% smile go stale: a fresh one may not jump
        _pushVol(150_000);
        _seedCallVault(1e8);
        _give(admin, usdc, 20e6);
        vm.startPrank(admin);
        usdc.approve(address(callVault), 20e6);
        callVault.donateUsdc(20e6);
        vm.stopPrank();

        (uint32 bid, uint64 avail) = callVault.quote(call110, Side.Buy, 200, address(0));
        assertGt(bid, 0);
        assertGt(avail, 0);
        assertLt(avail, 200, "bounded by USDC");
        assertEq(_sell(bob, call110, avail, 1), avail);
        assertEq(token.balanceOf(address(callVault), call110), avail);
    }

    function test_donatedAssetGrowsCallVaultCapitalAtOnce() public {
        _seedCallVault(1e8);
        (, uint64 before) = callVault.quote(call110, Side.Sell, type(uint64).max, address(0));
        uint256 capBefore = callVault.capitalAtRoll();
        uint256 navBefore = callVault.navUsd();

        _give(admin, wbtc, 1e8);
        vm.startPrank(admin);
        wbtc.approve(address(callVault), 1e8);
        callVault.donateAsset(1e8);
        vm.stopPrank();

        assertEq(clr.freeBalance(address(callVault), address(wbtc)), 2e8);
        assertEq(callVault.capitalAtRoll(), capBefore + 1e8);
        assertGt(callVault.navUsd(), navBefore);
        (, uint64 after_) = callVault.quote(call110, Side.Sell, type(uint64).max, address(0));
        assertGt(after_, before, "writes more without waiting for the roll");
    }

    function test_donateAssetIsAdminOnly() public {
        _give(alice, wbtc, 1e8);
        vm.startPrank(alice);
        wbtc.approve(address(callVault), 1e8);
        vm.expectRevert();
        callVault.donateAsset(1e8);
        vm.stopPrank();
    }

    function test_donateIsAdminOnly() public {
        _give(alice, usdc, 1e6);
        vm.startPrank(alice);
        usdc.approve(address(callVault), 1e6);
        vm.expectRevert();
        callVault.donateUsdc(1e6);
        vm.stopPrank();
    }

    function test_putVaultGoesLongAndCashesInAtRoll() public {
        vm.prank(lp);
        putVault.requestDeposit(100_000e6);
        putVault.rollEpoch(0);
        uint256 nav0 = putVault.navUsd();

        // No short to cover: the vault buys put100 outright and holds the tokens.
        (uint32 bid, uint64 avail) = putVault.quote(put100, Side.Buy, 20, address(0));
        assertGt(bid, 0);
        assertEq(avail, 20);
        assertEq(_sell(bob, put100, 20, 1), 20);
        assertEq(token.balanceOf(address(putVault), put100), 20);
        assertEq(clr.shortOf(bob, put100), 20);
        // Bought below fair value: NAV goes up by the spread, less the maker fee.
        assertGt(putVault.navUsd(), nav0);

        // Keeper payouts skip vaults; the roll cashes the longs in and redeposits the USDC.
        _expireAt(95_000);
        address[] memory holders = new address[](1);
        holders[0] = address(putVault);
        clr.redeemFor(holders, put100);
        assertEq(token.balanceOf(address(putVault), put100), 20);
        uint256 freeBefore = clr.freeBalance(address(putVault), address(usdc));
        putVault.rollEpoch(FRI_NOV06);
        assertEq(token.balanceOf(address(putVault), put100), 0);
        // payoff plus the long lots' settlement reserve minus the fee (0.60 - 0.1425 per lot)
        assertEq(clr.freeBalance(address(putVault), address(usdc)) - freeBefore, 20 * 50e6 + 20 * (0.6e6 - 0.1425e6));
        assertEq(usdc.balanceOf(address(putVault)), 0, "nothing idle in the vault");
    }

    /// Regression: donateUsdc on a USDC vault must not shrink the vault's unlimited approval to
    /// Clearing, or the next roll cannot redeposit the payout of the longs it holds.
    function test_donateToPutVaultKeepsRollWorking() public {
        vm.prank(lp);
        putVault.requestDeposit(100_000e6);
        putVault.rollEpoch(0);
        _give(admin, usdc, 1_000e6);
        vm.startPrank(admin);
        usdc.approve(address(putVault), 1_000e6);
        putVault.donateUsdc(1_000e6);
        vm.stopPrank();
        assertEq(usdc.allowance(address(putVault), address(clr)), type(uint256).max);

        assertEq(_sell(bob, put100, 20, 1), 20);
        _expireAt(95_000);
        uint256 freeBefore = clr.freeBalance(address(putVault), address(usdc));
        putVault.rollEpoch(FRI_NOV06);
        assertEq(token.balanceOf(address(putVault), put100), 0);
        assertGt(clr.freeBalance(address(putVault), address(usdc)), freeBefore);
    }

    function test_longCapPerSeries() public {
        vm.prank(lp);
        putVault.requestDeposit(500_000e6);
        putVault.rollEpoch(0);
        vm.prank(admin);
        putVault.setRisk(500, 2_000, 30, 200, 30 minutes, 2 hours, 10_000);
        assertEq(_sell(bob, put100, 50, 1), 30);
        (, uint64 avail) = putVault.quote(put100, Side.Buy, 10, address(0));
        assertEq(avail, 0);
    }

    function test_openInterestCap() public {
        _seedCallVault(5e8);
        vm.prank(admin);
        callVault.setRisk(500, 2_000, 30, 200, 1 hours, 2 hours, 10_000);
        assertEq(_buy(alice, call110, 50, 1000), 30);
        (, uint64 avail) = callVault.quote(call110, Side.Sell, 1, address(0));
        assertEq(avail, 0);
    }

    function test_noQuoteWhenStaleOrClose() public {
        _seedCallVault(1e8);
        vm.warp(block.timestamp + 16 minutes);
        (, uint64 avail) = callVault.quote(call110, Side.Sell, 10, address(0));
        assertEq(avail, 0, "stale vol");

        _pushVol(500_000);
        vm.warp(block.timestamp + 3 hours);
        _pushVol(500_000);
        (, avail) = callVault.quote(call110, Side.Sell, 10, address(0));
        assertEq(avail, 0, "stale spot");

        vm.prank(admin);
        btcFeed.pushPrice(104_000e8);
        (, avail) = callVault.quote(call110, Side.Sell, 10, address(0));
        assertEq(avail, 10);

        vm.prank(admin);
        callVault.pause(true);
        (, avail) = callVault.quote(call110, Side.Sell, 10, address(0));
        assertEq(avail, 0, "paused");
    }

    // ---------------------------------------------------------------- stale vol: closing only

    function test_staleVolLetsLongsSellBackAtTwiceTheSpread() public {
        _seedCallVault(1e8);
        _buy(alice, call110, 10, 500);
        (uint32 freshBid,) = callVault.quote(call110, Side.Buy, 50, alice);
        assertEq(freshBid, 393);

        vm.warp(block.timestamp + 16 minutes); // keeper behind: the vol is stale
        assertFalse(ivFeed.isFresh(BTC, FRI_NOV06));
        (, uint64 avail) = callVault.quote(call110, Side.Buy, 50, address(0));
        assertEq(avail, 0, "nobody in particular: no quote");
        (, avail) = callVault.quote(call110, Side.Buy, 50, bob);
        assertEq(avail, 0, "bob holds nothing: selling would open a short");
        (, avail) = callVault.quote(call110, Side.Sell, 50, alice);
        assertEq(avail, 0, "alice has no short: buying would open a long");

        (uint32 bid, uint64 forAlice) = callVault.quote(call110, Side.Buy, 50, alice);
        assertEq(forAlice, 10, "her whole long");
        assertEq(bid, 373, "393 less another 5%");

        vm.expectRevert();
        _sell(bob, call110, 5, 1); // would write a new short at a stale vol

        assertEq(_sell(alice, call110, 25, 1), 10);
        assertEq(token.balanceOf(alice, call110), 0);
        assertEq(clr.shortOf(alice, call110), 0, "she wrote nothing");
        assertEq(clr.shortOf(address(callVault), call110), 0);
        _assertBacked(call110);
    }

    function test_staleVolLetsShortsBuyBack() public {
        _seedCallVault(1e8);
        _give(admin, usdc, 10_000e6);
        vm.startPrank(admin);
        usdc.approve(address(callVault), 10_000e6);
        callVault.donateUsdc(10_000e6);
        vm.stopPrank();
        _deposit(bob, wbtc, 1e8);
        assertEq(_sell(bob, call110, 5, 1), 5); // bob writes 5 to the vault
        assertEq(clr.shortOf(bob, call110), 5);
        (uint32 freshAsk,) = callVault.quote(call110, Side.Sell, 5, bob);

        vm.warp(block.timestamp + 16 minutes);
        (uint32 ask, uint64 avail) = callVault.quote(call110, Side.Sell, 50, bob);
        assertEq(avail, 5, "his whole short");
        assertEq(ask, uint256(freshAsk) * 10_500 / 10_000, "ask another 5% up");
        (, avail) = callVault.quote(call110, Side.Sell, 50, alice);
        assertEq(avail, 0, "alice has no short");

        assertEq(_buy(bob, call110, 50, 1_000), 5);
        assertEq(clr.shortOf(bob, call110), 0);
        assertEq(token.balanceOf(bob, call110), 0, "no new long");
        _assertBacked(call110);
    }

    function test_staleVolClosingEndsAfterSixHours() public {
        _seedCallVault(1e8);
        _buy(alice, call110, 10, 500);
        vm.warp(block.timestamp + 6 hours);
        vm.prank(admin);
        btcFeed.pushPrice(104_000e8); // spot itself stays fresh
        (, uint64 avail) = callVault.quote(call110, Side.Buy, 50, alice);
        assertEq(avail, 10, "6 h old: still closable");
        vm.warp(block.timestamp + 1);
        (, avail) = callVault.quote(call110, Side.Buy, 50, alice);
        assertEq(avail, 0, "older: no quote at all");
    }

    function test_fillRestingNeedsFreshVol() public {
        _seedCallVault(1e8);
        _deposit(mm, usdc, 100_000e6);
        _bid(mm, call110, 600, 5); // above the vault ask
        vm.warp(block.timestamp + 16 minutes);
        vm.expectRevert(ProtocolVault.InvalidAmount.selector);
        callVault.fillResting(call110, Side.Sell, 5);
    }

    function test_noQuoteForOtherType() public {
        _seedCallVault(1e8);
        (, uint64 avail) = callVault.quote(put100, Side.Sell, 10, address(0));
        assertEq(avail, 0);
    }

    // ---------------------------------------------------------------- NAV and epochs

    function test_bootstrapMintsSharesAtSpot() public {
        _seedCallVault(1e8);
        assertEq(callVault.balanceOf(lp), 104_000e18); // 1 share = $1
        assertEq(callVault.navUsd(), 104_000e18);
        assertEq(callVault.epoch(), 1);
    }

    function test_saleRaisesNavBySpread() public {
        _seedCallVault(1e8);
        _buy(alice, call110, 10, 500);
        uint256 nav = callVault.navUsd();
        // Earned premium (436 ticks, minus maker fee) minus fair value of what was sold.
        assertGt(nav, 104_000e18);
        assertLt(nav, 104_000e18 + 200e18);
    }

    function test_navNeedsFreshVolWhileShort() public {
        _seedCallVault(1e8);
        _buy(alice, call110, 1, 500);
        vm.warp(block.timestamp + 1 hours);
        vm.expectRevert();
        callVault.navUsd();
    }

    function test_rollNeedsSettledExpiry() public {
        _seedCallVault(1e8);
        _buy(alice, call110, 10, 500);
        vm.expectRevert(abi.encodeWithSelector(ProtocolVault.EpochNotReady.selector, FRI_NOV06));
        callVault.rollEpoch(FRI_NOV06); // not yet expired
        vm.expectRevert(abi.encodeWithSelector(ProtocolVault.EpochNotReady.selector, FRI_OCT30));
        callVault.rollEpoch(FRI_OCT30); // not a listed expiry
        // Expired but not settled
        vm.warp(FRI_NOV06 + 1);
        vm.expectRevert(abi.encodeWithSelector(ProtocolVault.EpochNotReady.selector, FRI_NOV06));
        callVault.rollEpoch(FRI_NOV06);
    }

    function test_fullEpochCycle() public {
        _seedCallVault(1e8);
        _buy(alice, call110, 10, 500);
        uint256 premium = clr.freeBalance(address(callVault), address(usdc));

        // Queued during the week: lp redeems half, lp2 deposits 1 BTC.
        vm.prank(lp);
        callVault.requestRedeem(52_000e18);
        vm.prank(lp2);
        callVault.requestDeposit(1e8);

        _expireAt(115_000); // ITM: payoff 43 478 sats per lot
        callVault.rollEpoch(FRI_NOV06);

        uint256 freeBtc = 1e8 - 10 * 43_478 - 10 * 150; // payoff and the writer's settlement fee
        uint256 nav = freeBtc * 115_000 * 1e10 + premium * 1e12;
        assertEq(clr.shortOf(address(callVault), call110), 0, "collected");
        (,,,,,, uint256 navPerShare) = callVault.epochs(1);
        assertEq(navPerShare, nav * 1e18 / 104_000e18);

        vm.prank(lp);
        callVault.claim();
        vm.prank(lp2);
        callVault.claim();
        // Half the vault, paid pro rata in WBTC and USDC.
        assertApproxEqAbs(wbtc.balanceOf(lp), 9e8 + freeBtc / 2, 1);
        assertApproxEqAbs(usdc.balanceOf(lp), 1_000_000e6 + premium / 2, 1);
        assertEq(callVault.balanceOf(lp), 52_000e18);
        // lp2: 1 BTC at $115 000 over the new NAV per share.
        assertEq(callVault.balanceOf(lp2), uint256(115_000e18) * 1e18 / navPerShare);
        assertEq(callVault.epoch(), 2);
    }

    function test_redeemLimitedToFreeFunds() public {
        _seedCallVault(1e8);
        // A Nov 27 call keeps 0.8 BTC locked across the Nov 6 roll.
        uint64[] memory s = new uint64[](1);
        s[0] = 120000;
        vm.prank(keeper);
        registry.createExpiry(BTC, FRI_NOV27, s);
        uint256 call120 = registry.listSeries(BTC, FRI_NOV27)[0];
        _pushVolFor(FRI_NOV27);
        _noExpiryCap(callVault);
        _buy(alice, call120, 80, 2000);

        vm.prank(lp);
        callVault.requestRedeem(104_000e18); // everything
        _expireAt(100_000);
        vm.prank(admin);
        btcFeed.pushPrice(100_000e8);
        _pushVolFor(FRI_NOV27);
        callVault.rollEpoch(FRI_NOV06);
        vm.prank(lp);
        callVault.claim();

        // Only the free 0.2 BTC and the premium left; the unfilled shares came back to lp.
        assertEq(clr.freeBalance(address(callVault), address(wbtc)), 0);
        assertEq(clr.freeBalance(address(callVault), address(usdc)), 0);
        assertEq(clr.shortOf(address(callVault), call120), 80);
        uint256 left = callVault.balanceOf(lp);
        assertGt(left, 0);
        assertEq(callVault.totalSupply(), left);
        assertEq(wbtc.balanceOf(lp), 9e8 + 0.2e8);
    }

    /// @dev Defaults, except one expiry may use all the collateral.
    function _noExpiryCap(ProtocolVault v) internal {
        vm.prank(admin);
        v.setRisk(500, 2_000, 1_000, 200, 1 hours, 2 hours, 10_000);
    }

    function test_expiryCapSpreadsCollateralAcrossExpiries() public {
        _seedCallVault(1e8); // 100 lots of collateral, half of it per expiry by default
        assertEq(callVault.maxExpiryBps(), 5_000);
        (, uint64 avail) = callVault.quote(call110, Side.Sell, 100, address(0));
        assertEq(avail, 50);
        assertEq(_buy(alice, call110, 100, 2000), 50);

        // Another strike of the same expiry: 50 locked + 50 free -> cap 50, all used.
        uint64[] memory k = new uint64[](1);
        k[0] = 120000;
        vm.prank(keeper);
        registry.addStrikes(BTC, FRI_NOV06, k);
        uint256 call120 = SeriesId.encode(Series(BTC, OptionType.Call, FRI_NOV06, 120000));
        (, avail) = callVault.quote(call120, Side.Sell, 10, address(0));
        assertEq(avail, 0);

        // A later expiry still gets half of what is free.
        vm.prank(keeper);
        registry.createExpiry(BTC, FRI_NOV27, k);
        _pushVolFor(FRI_NOV27);
        uint256 nov27 = registry.listSeries(BTC, FRI_NOV27)[0];
        (, avail) = callVault.quote(nov27, Side.Sell, 100, address(0));
        assertEq(avail, 25);
    }

    function _pushVolFor(uint64 expiry) internal {
        uint64[] memory e = new uint64[](1);
        e[0] = expiry;
        IIvFeed.Smile[] memory sm = new IIvFeed.Smile[](1);
        sm[0] = IIvFeed.Smile(500_000, 0, 0, 0);
        vm.prank(keeper);
        ivFeed.push(BTC, e, sm);
    }

    function test_cancelBeforeRoll() public {
        _seedCallVault(1e8);
        vm.prank(lp2);
        callVault.requestDeposit(0.5e8);
        vm.prank(lp2);
        callVault.cancelRequest();
        assertEq(wbtc.balanceOf(lp2), 10e8);
        assertEq(callVault.pendingDeposits(), 0);
    }

    /// Two LPs in, both out after an expiry with no trades: nobody gains, rounding favours the vault.
    function testFuzz_lpRoundTripConserves(uint256 a, uint256 b) public {
        a = bound(a, 1e4, 10e8);
        b = bound(b, 1e4, 10e8);
        _give(lp, wbtc, 10e8);
        _seedCallVault(a);
        vm.prank(lp2);
        callVault.requestDeposit(b);
        // Second roll needs a settled expiry: let Nov 6 pass with no positions.
        vm.warp(FRI_NOV06 + 1);
        vm.prank(admin);
        btcFeed.pushPrice(104_000e8);
        callVault.rollEpoch(FRI_NOV06);
        vm.prank(lp2);
        callVault.claim();

        uint256 sharesA = callVault.balanceOf(lp);
        uint256 sharesB = callVault.balanceOf(lp2);
        vm.prank(lp);
        callVault.requestRedeem(sharesA);
        vm.prank(lp2);
        callVault.requestRedeem(sharesB);
        uint64[] memory s = new uint64[](1);
        s[0] = 110000;
        vm.prank(keeper);
        registry.createExpiry(BTC, FRI_NOV27, s);
        vm.warp(FRI_NOV27 + 1);
        vm.prank(admin);
        btcFeed.pushPrice(104_000e8);
        callVault.rollEpoch(FRI_NOV27);
        vm.prank(lp);
        callVault.claim();
        vm.prank(lp2);
        callVault.claim();

        uint256 outA = wbtc.balanceOf(lp) + a - 20e8;
        uint256 outB = wbtc.balanceOf(lp2) + b - 10e8;
        assertLe(outA, a);
        assertLe(outB, b);
        assertApproxEqAbs(outA, a, 2);
        assertApproxEqAbs(outB, b, 2);
    }

    // ------------------------------------------------------------ Dec 6 2026 contract review

    function _seedPutVault(uint256 amount) internal {
        vm.prank(lp);
        putVault.requestDeposit(amount);
        putVault.rollEpoch(0);
        vm.prank(lp);
        putVault.claim();
    }

    /// The vault must not value its open options at a spot older than its own maxSpotAge.
    function test_navRefusesStaleSpot() public {
        _seedPutVault(500_000e6);
        assertGt(_buy(alice, put100, 5, 2000), 0);
        vm.warp(block.timestamp + 3 hours); // spot is now 3 h old: under the oracle's 26 h, over the vault's 2 h
        _pushVol(500_000);
        vm.expectRevert(abi.encodeWithSelector(ProtocolVault.StaleSpot.selector, BTC));
        putVault.navUsd();
    }

    function test_setRiskRejectsZeroSpread() public {
        vm.prank(admin);
        vm.expectRevert(ProtocolVault.InvalidConfig.selector);
        putVault.setRisk(0, 2_000, 1_000, 200, 1 hours, 2 hours, 5_000);
    }

    /// After settlement both legs must go through redeem / claimShort, which charge the settlement fee.
    function test_netPositionsOnlyBeforeSettlement() public {
        _deposit(mm, wbtc, 1e8);
        _ask(mm, call110, 250, 10);
        _buy(alice, call110, 10, 250);
        vm.prank(alice);
        token.safeTransferFrom(alice, mm, call110, 4, "");
        _expireAt(120_000);
        vm.prank(mm);
        vm.expectRevert(abi.encodeWithSelector(IClearing.SeriesNotTradable.selector, call110));
        clr.netPositions(call110);
    }

    /// A busy window: 600 rounds in the last 30 minutes still settles by TWAP.
    function test_twapWalksSixHundredRounds() public {
        uint64 start = FRI_NOV06 - 30 minutes;
        vm.warp(FRI_NOV06);
        vm.startPrank(admin);
        btcFeed.pushPriceAt(100_000e8, start - 10);
        for (uint256 i; i < 600; ++i) {
            btcFeed.pushPriceAt(int256(100_000e8 + (i % 2) * 100e8), uint64(start + i * 3));
        }
        vm.stopPrank();
        (uint80 latest,,,,) = btcFeed.latestRoundData();
        uint256 g = gasleft();
        uint256 p = oracle.finalize(BTC, FRI_NOV06, latest);
        emit log_named_uint("finalize gas, 600 rounds", g - gasleft());
        assertGt(p, 100_000e8);
        assertLt(p, 100_100e8);
    }
}
