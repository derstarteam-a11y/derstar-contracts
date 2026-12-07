// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {TradingBase} from "./TradingBase.t.sol";
import {IvFeed} from "../src/core/IvFeed.sol";
import {AgentRegistry} from "../src/core/AgentRegistry.sol";
import {IIvFeed} from "../src/interfaces/IIvFeed.sol";
import {IOrderBook} from "../src/interfaces/IOrderBook.sol";
import {IAgentRegistry} from "../src/interfaces/IAgentRegistry.sol";
import {Side} from "../src/types/DerstarTypes.sol";

/// API wallets: `bot` is mm's agent and trades for mm through execAs. Flat 50% vol: the BTC 110k
/// call marks at 414 ticks. mm's bot has a 50% band, so 205..623 ticks pass.
contract AgentsTest is TradingBase {
    address internal bot = makeAddr("bot");
    IvFeed internal ivFeed;

    function setUp() public override {
        super.setUp();
        ivFeed = new IvFeed(admin, keeper);
        agents.init(address(book), address(0), registry, oracle, ivFeed);
        _pushVol(500_000);
        _deposit(mm, wbtc, 1e8);
        _deposit(mm, usdc, 10_000e6);
        vm.prank(mm);
        agents.setAgent(bot, uint64(block.timestamp + 30 days), 5_000, 1_000_000e6);
    }

    function _pushVol(uint32 atm) internal {
        uint64[] memory e = new uint64[](1);
        e[0] = FRI_NOV06;
        IIvFeed.Smile[] memory sm = new IIvFeed.Smile[](1);
        sm[0] = IIvFeed.Smile(atm, 0, 0, 0);
        vm.prank(keeper);
        ivFeed.push(BTC, e, sm);
    }

    function _one(bytes memory call) internal pure returns (bytes[] memory calls) {
        calls = new bytes[](1);
        calls[0] = call;
    }

    function _placeCall(Side side, uint32 ticks, uint64 lots) internal view returns (bytes memory) {
        IOrderBook.OrderParams[] memory o = new IOrderBook.OrderParams[](1);
        o[0] = IOrderBook.OrderParams(call110, side, ticks, lots);
        return abi.encodeCall(IOrderBook.placeOrders, (o));
    }

    // ------------------------------------------------------------ registry

    function test_setAgentAndExpiry() public {
        assertTrue(agents.isAgent(mm, bot));
        assertFalse(agents.isAgent(alice, bot), "agent of mm only");
        vm.warp(block.timestamp + 30 days + 1);
        assertFalse(agents.isAgent(mm, bot), "expired");
    }

    function test_revoke() public {
        vm.prank(mm);
        vm.expectEmit(address(agents));
        emit IAgentRegistry.AgentSet(mm, bot, 0);
        agents.setAgent(bot, uint64(0));
        assertFalse(agents.isAgent(mm, bot));
        vm.prank(bot);
        vm.expectRevert(abi.encodeWithSelector(IOrderBook.NotAgent.selector, mm, bot));
        book.execAs(mm, _one(_placeCall(Side.Sell, 250, 1)));
    }

    function test_setAgentRejectsBadInput() public {
        vm.startPrank(mm);
        vm.expectRevert(abi.encodeWithSelector(IAgentRegistry.InvalidAgent.selector, address(0)));
        agents.setAgent(address(0), uint64(block.timestamp + 1));
        vm.expectRevert(abi.encodeWithSelector(IAgentRegistry.InvalidAgent.selector, mm));
        agents.setAgent(mm, uint64(block.timestamp + 1));
        vm.expectRevert(abi.encodeWithSelector(IAgentRegistry.InvalidExpiry.selector, uint64(block.timestamp)));
        agents.setAgent(bot, uint64(block.timestamp));
        vm.stopPrank();
    }

    // ------------------------------------------------------------ trading as the account

    function test_agentPlacesAndCancelsForAccount() public {
        bytes[] memory calls = new bytes[](2);
        calls[0] = _placeCall(Side.Sell, 250, 10);
        calls[1] = _placeCall(Side.Buy, 200, 5);
        vm.prank(bot);
        book.execAs(mm, calls);

        uint64 ask = book.nextOrderId() - 1;
        uint64 bid = book.nextOrderId();
        (address maker,,,,) = book.getOrder(ask);
        assertEq(maker, mm, "order is mm's");
        (maker,,,,) = book.getOrder(bid);
        assertEq(maker, mm);
        assertEq(clr.reservedBalance(mm, address(wbtc)), 0.1e8, "reserved from mm");

        // A plain cancel from the agent key is refused: agents act only through execAs.
        vm.prank(bot);
        vm.expectRevert(abi.encodeWithSelector(IOrderBook.NotOrderOwner.selector, ask));
        book.cancel(ask);

        uint64[] memory ids = new uint64[](2);
        (ids[0], ids[1]) = (ask, bid);
        vm.prank(bot);
        book.execAs(mm, _one(abi.encodeCall(IOrderBook.cancelMany, (ids))));
        assertEq(clr.reservedBalance(mm, address(wbtc)), 0);
        assertEq(clr.reservedBalance(mm, address(usdc)), 0);
        assertEq(clr.freeBalance(mm, address(usdc)), 10_000e6);
    }

    function test_agentReplaces() public {
        uint64 a = _ask(mm, call110, 250, 10);
        vm.prank(bot);
        book.execAs(mm, _one(abi.encodeCall(IOrderBook.replace, (a, 260, 4))));
        (address maker,,, uint32 ticks, uint64 left) = book.getOrder(book.nextOrderId());
        assertEq(maker, mm);
        assertEq(ticks, 260);
        assertEq(left, 4);
    }

    function test_agentTakesWithAccountFunds() public {
        _deposit(carol, wbtc, 1e8);
        _ask(carol, call110, 250, 10);
        uint256 mmUsdc = usdc.balanceOf(mm);
        vm.prank(bot);
        book.execAs(mm, _one(abi.encodeCall(IOrderBook.buy, (call110, 10, 250, 10, NO_DEADLINE))));
        assertEq(token.balanceOf(mm, call110), 10, "options go to mm");
        assertEq(token.balanceOf(bot, call110), 0);
        assertLt(usdc.balanceOf(mm), mmUsdc, "mm pays");
        _assertBacked(call110);
    }

    function test_strangerCannotAct() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IOrderBook.NotAgent.selector, mm, alice));
        book.execAs(mm, _one(_placeCall(Side.Sell, 250, 1)));
    }

    function test_expiredAgentCannotAct() public {
        vm.warp(block.timestamp + 30 days + 1);
        vm.prank(bot);
        vm.expectRevert(abi.encodeWithSelector(IOrderBook.NotAgent.selector, mm, bot));
        book.execAs(mm, _one(_placeCall(Side.Sell, 250, 1)));
    }

    function test_batchIsAllOrNothing() public {
        bytes[] memory calls = new bytes[](2);
        calls[0] = _placeCall(Side.Sell, 250, 10);
        calls[1] = _placeCall(Side.Buy, 0, 1); // invalid price
        uint64 next = book.nextOrderId();
        vm.prank(bot);
        vm.expectRevert(abi.encodeWithSelector(IOrderBook.InvalidPrice.selector, uint32(0)));
        book.execAs(mm, calls);
        assertEq(book.nextOrderId(), next, "nothing placed");
        assertEq(clr.reservedBalance(mm, address(wbtc)), 0);
    }

    function test_accountBatchesItsOwnCalls() public {
        bytes[] memory calls = new bytes[](2);
        calls[0] = _placeCall(Side.Sell, 250, 10);
        calls[1] = _placeCall(Side.Sell, 260, 10);
        vm.prank(mm);
        book.execAs(mm, calls);
        (address maker,,,,) = book.getOrder(book.nextOrderId());
        assertEq(maker, mm);
    }

    function test_noNesting() public {
        bytes[] memory inner = _one(_placeCall(Side.Sell, 250, 1));
        vm.prank(bot);
        vm.expectRevert(IOrderBook.InvalidConfig.selector);
        book.execAs(mm, _one(abi.encodeCall(IOrderBook.execAs, (mm, inner))));
    }

    function test_agentGetsNoAdminRights() public {
        vm.prank(bot);
        vm.expectRevert(); // AccessControl: the agent key holds no role
        book.execAs(mm, _one(abi.encodeCall(book.setMaxFillsPerTx, (1))));
    }

    /// After a batch the agent key is itself again: its own orders are its own.
    function test_actorClearedAfterBatch() public {
        _give(bot, wbtc, 1e8);
        _deposit(bot, wbtc, 1e8);
        vm.prank(bot);
        book.execAs(mm, _one(_placeCall(Side.Sell, 250, 1)));
        uint64 own = _ask(bot, call110, 300, 1);
        (address maker,,,,) = book.getOrder(own);
        assertEq(maker, bot);
    }

    // ------------------------------------------------------------ price band and daily limit (Dec 6 review)

    /// The Dec 6 attack: the bot asks at the top tick from its own wallet and has mm buy into it.
    function test_selfDealingAtWildPriceIsRefused() public {
        _give(bot, wbtc, 1e8);
        _deposit(bot, wbtc, 1e8);
        vm.prank(bot);
        book.placeOrder(call110, Side.Sell, 65535, 10);
        vm.prank(bot);
        vm.expectRevert(abi.encodeWithSelector(IAgentRegistry.PriceOutOfBand.selector, call110, uint32(65535), 414));
        book.execAs(mm, _one(abi.encodeCall(IOrderBook.buy, (call110, 10, 65535, 0, NO_DEADLINE))));
    }

    /// The other way round: mm's long sold for one tick into the bot's bid.
    function test_dumpingTheAccountsLongIsRefused() public {
        _deposit(carol, wbtc, 1e8);
        _ask(carol, call110, 420, 10);
        _buy(mm, call110, 10, 420);
        vm.prank(bot);
        vm.expectRevert(abi.encodeWithSelector(IAgentRegistry.PriceOutOfBand.selector, call110, uint32(1), 414));
        book.execAs(mm, _one(abi.encodeCall(IOrderBook.sell, (call110, 10, 1, 0, NO_DEADLINE))));
        vm.prank(bot);
        vm.expectRevert(abi.encodeWithSelector(IAgentRegistry.PriceOutOfBand.selector, call110, uint32(10), 414));
        book.execAs(mm, _one(_placeCall(Side.Sell, 10, 10)));
    }

    function test_defaultBandIsTwentyPercent() public {
        vm.prank(mm);
        agents.setAgent(bot, uint64(block.timestamp + 1 days));
        // 1.2 * 414 = 496, plus 2 ticks of slack: a bid at 498 passes, 499 does not.
        vm.prank(bot);
        book.execAs(mm, _one(_placeCall(Side.Buy, 498, 1)));
        vm.prank(bot);
        vm.expectRevert(abi.encodeWithSelector(IAgentRegistry.PriceOutOfBand.selector, call110, uint32(499), 414));
        book.execAs(mm, _one(_placeCall(Side.Buy, 499, 1)));
        uint64 bid = book.nextOrderId();
        vm.prank(mm);
        book.cancel(bid);
        // 0.8 * 414 = 331, minus 2: an ask at 329 passes, 328 does not.
        vm.prank(bot);
        book.execAs(mm, _one(_placeCall(Side.Sell, 329, 1)));
        vm.prank(bot);
        vm.expectRevert(abi.encodeWithSelector(IAgentRegistry.PriceOutOfBand.selector, call110, uint32(328), 414));
        book.execAs(mm, _one(_placeCall(Side.Sell, 328, 1)));
    }

    function test_dailyLimit() public {
        // 1,000 USDC a day; one lot at the 414-tick mark counts 414 * 0.05 = 20.70 USDC.
        vm.prank(mm);
        agents.setAgent(bot, uint64(block.timestamp + 30 days), 5_000, 1_000e6);
        vm.prank(bot);
        book.execAs(mm, _one(_placeCall(Side.Sell, 420, 47))); // 47 * 21.00 = 987 USDC
        vm.prank(bot);
        vm.expectRevert(
            abi.encodeWithSelector(IAgentRegistry.DailyLimitExceeded.selector, mm, bot, 987e6 + 21e6, 1_000e6)
        );
        book.execAs(mm, _one(_placeCall(Side.Sell, 420, 1)));
        // A new UTC day starts the count again.
        vm.warp(block.timestamp + 1 days);
        vm.prank(admin);
        btcFeed.pushPrice(104_000e8);
        _pushVol(500_000);
        vm.prank(bot);
        book.execAs(mm, _one(_placeCall(Side.Sell, 420, 1)));
    }

    function test_noAgentTradingWithoutFreshVol() public {
        vm.warp(block.timestamp + 16 minutes);
        vm.prank(bot);
        vm.expectRevert(abi.encodeWithSelector(IAgentRegistry.MarkUnavailable.selector, call110));
        book.execAs(mm, _one(_placeCall(Side.Sell, 420, 1)));
        // The account's own batches are not limited.
        vm.prank(mm);
        book.execAs(mm, _one(_placeCall(Side.Sell, 65535, 1)));
    }

    function test_onlyTheBookAndStopsMayCount() public {
        vm.expectRevert(abi.encodeWithSelector(IAgentRegistry.NotCaller.selector, address(this)));
        agents.use(mm, bot, call110, Side.Buy, 1, 1);
        vm.expectRevert(abi.encodeWithSelector(IAgentRegistry.NotCaller.selector, address(this)));
        agents.useStop(mm, bot, call110, Side.Buy, 1, 1, 1);
    }

    function test_initOnceByDeployer() public {
        vm.expectRevert(IAgentRegistry.AlreadyInitialized.selector);
        agents.init(address(1), address(1), registry, oracle, ivFeed);
        AgentRegistry fresh = new AgentRegistry();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IAgentRegistry.NotCaller.selector, alice));
        fresh.init(address(book), address(0), registry, oracle, ivFeed);
    }

    function test_limitsMustBeSet() public {
        vm.startPrank(mm);
        vm.expectRevert(abi.encodeWithSelector(IAgentRegistry.InvalidLimits.selector, uint16(0), uint128(1)));
        agents.setAgent(bot, uint64(block.timestamp + 1 days), 0, 1);
        vm.expectRevert(abi.encodeWithSelector(IAgentRegistry.InvalidLimits.selector, uint16(5_001), uint128(1)));
        agents.setAgent(bot, uint64(block.timestamp + 1 days), 5_001, 1);
        vm.expectRevert(abi.encodeWithSelector(IAgentRegistry.InvalidLimits.selector, uint16(100), uint128(0)));
        agents.setAgent(bot, uint64(block.timestamp + 1 days), 100, 0);
        vm.stopPrank();
    }
}
