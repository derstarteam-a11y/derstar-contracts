// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {IAgentRegistry} from "../interfaces/IAgentRegistry.sol";
import {ISeriesRegistry} from "../interfaces/ISeriesRegistry.sol";
import {IOracleAdapter} from "../interfaces/IOracleAdapter.sol";
import {IIvFeed} from "../interfaces/IIvFeed.sol";
import {Side, Series, OptionType} from "../types/DerstarTypes.sol";
import {SeriesId} from "../libraries/SeriesId.sol";
import {BlackScholes} from "../libraries/BlackScholes.sol";

/// @title AgentRegistry
/// @notice API wallets. An account names agent keys (a trading bot's hot key) and how long each may
/// act. OrderBook (through execAs) and StopOrders let an agent trade in the account's name: place,
/// replace and cancel orders and stops, and take liquidity, all with the account's own funds. An
/// agent cannot withdraw, transfer tokens or name other agents: those need the account's own key.
///
/// A leaked agent key could still move money out by trading with its owner's own orders at a wild
/// price. So every price an agent sets (an order's price, a taker's limit) must lie within the
/// account's band around the model price (Black-Scholes from Chainlink spot and the IvFeed smile),
/// a stop's limit within the band around its trigger, and what an agent trades is counted against a daily limit in USDC, valued at the
/// higher of its price and the model price. Without a fresh model price agents cannot trade.
///
/// Holds no funds and has no admin: each account manages only its own agents. The deployer wires
/// the callers once.
contract AgentRegistry is IAgentRegistry {
    /// @notice Widest band an account may allow: 50% around the model price.
    uint16 public constant MAX_BAND_BPS = 5_000;
    /// @notice Used by setAgent(agent, validUntil): a 20% band and 10,000 USDC a day.
    uint16 public constant DEFAULT_BAND_BPS = 2_000;
    uint128 public constant DEFAULT_DAILY_LIMIT = 10_000e6;
    /// @notice Room for rounding on options worth only a few ticks.
    uint256 public constant SLACK_TICKS = 2;
    uint256 internal constant BPS = 10_000;
    uint256 internal constant MAX_SPOT_AGE = 2 hours;

    struct Agent {
        uint64 until;
        uint16 bandBps;
        uint32 day;
        uint128 dailyLimit;
        uint128 used;
    }

    mapping(address account => mapping(address agent => Agent)) public agentOf;

    address public immutable deployer;
    address public book;
    address public stops;
    ISeriesRegistry public registry;
    IOracleAdapter public oracle;
    IIvFeed public ivFeed;

    constructor() {
        deployer = msg.sender;
    }

    /// @notice One-time wiring by the deployer: OrderBook and StopOrders are deployed after this.
    function init(address book_, address stops_, ISeriesRegistry registry_, IOracleAdapter oracle_, IIvFeed ivFeed_)
        external
    {
        if (msg.sender != deployer) revert NotCaller(msg.sender);
        if (book != address(0)) revert AlreadyInitialized();
        (book, stops, registry, oracle, ivFeed) = (book_, stops_, registry_, oracle_, ivFeed_);
    }

    /// @notice Lets `agent` trade for the caller until `validUntil` (unix seconds) with the default
    /// band and daily limit; 0 revokes at once.
    function setAgent(address agent, uint64 validUntil) external {
        _set(agent, validUntil, DEFAULT_BAND_BPS, DEFAULT_DAILY_LIMIT);
    }

    /// @param bandBps how far from the model price the agent's prices may be, 1..MAX_BAND_BPS
    /// @param dailyLimit USDC (6 decimals) the agent may trade per UTC day, > 0
    function setAgent(address agent, uint64 validUntil, uint16 bandBps, uint128 dailyLimit) external {
        _set(agent, validUntil, bandBps, dailyLimit);
    }

    function _set(address agent, uint64 validUntil, uint16 bandBps, uint128 dailyLimit) internal {
        if (agent == address(0) || agent == msg.sender) revert InvalidAgent(agent);
        if (validUntil != 0 && validUntil <= block.timestamp) revert InvalidExpiry(validUntil);
        if (validUntil != 0 && (bandBps == 0 || bandBps > MAX_BAND_BPS || dailyLimit == 0)) {
            revert InvalidLimits(bandBps, dailyLimit);
        }
        Agent storage a = agentOf[msg.sender][agent];
        (a.until, a.bandBps, a.dailyLimit) = (validUntil, bandBps, dailyLimit);
        emit AgentSet(msg.sender, agent, validUntil);
        emit AgentLimitsSet(msg.sender, agent, bandBps, dailyLimit);
    }

    function agentUntil(address account, address agent) external view returns (uint64) {
        return agentOf[account][agent].until;
    }

    function isAgent(address account, address agent) external view returns (bool) {
        return agentOf[account][agent].until >= block.timestamp;
    }

    /// @notice Checks one price an agent sets for `account` against the model price and counts the
    /// trade against the daily limit. Called by OrderBook inside execAs.
    function use(address account, address agent, uint256 seriesId, Side side, uint32 priceTicks, uint64 lots) external {
        if (msg.sender != book) revert NotCaller(msg.sender);
        if (account == agent) return; // the account's own batch: no limits
        _use(account, agent, seriesId, side, priceTicks, lots, markTicks(seriesId));
    }

    /// @notice For a stop placed by an agent (StopOrders.placeAs): the stop's limit must sit in the
    /// band around its trigger, the mark at which it will fire. A stop whose trigger is already hit
    /// fires at once, and its limit then also lies within the band of the current mark.
    function useStop(
        address account,
        address agent,
        uint256 seriesId,
        Side side,
        uint32 limitTicks,
        uint64 lots,
        uint32 triggerTicks
    ) external {
        if (msg.sender != stops) revert NotCaller(msg.sender);
        _use(account, agent, seriesId, side, limitTicks, lots, triggerTicks);
    }

    function _use(
        address account,
        address agent,
        uint256 seriesId,
        Side side,
        uint32 priceTicks,
        uint64 lots,
        uint256 ref
    ) internal {
        Agent storage a = agentOf[account][agent];
        if (side == Side.Buy) {
            if (priceTicks > ref * (BPS + a.bandBps) / BPS + SLACK_TICKS) {
                revert PriceOutOfBand(seriesId, priceTicks, ref);
            }
        } else if (priceTicks + SLACK_TICKS < ref * (BPS - a.bandBps) / BPS) {
            revert PriceOutOfBand(seriesId, priceTicks, ref);
        }

        uint256 ticks = priceTicks > ref ? priceTicks : ref;
        // forge-lint: disable-next-line(unsafe-typecast) -- ticks is at most a uint32 here
        uint256 value = registry.premiumForTicks(seriesId, uint32(ticks), lots);
        // forge-lint: disable-next-line(unsafe-typecast) -- days since 1970 fit in 32 bits
        uint32 today = uint32(block.timestamp / 1 days);
        uint256 used = (a.day == today ? a.used : 0) + value;
        if (used > a.dailyLimit) revert DailyLimitExceeded(account, agent, used, a.dailyLimit);
        a.day = today;
        // forge-lint: disable-next-line(unsafe-typecast) -- below dailyLimit, a uint128
        a.used = uint128(used);
    }

    /// @notice Model price per contract in ticks (Black-Scholes, Chainlink spot, IvFeed smile).
    /// Reverts when vol is stale or spot is unavailable or older than 2 hours.
    function markTicks(uint256 seriesId) public view returns (uint256) {
        Series memory s = SeriesId.decode(seriesId);
        if (address(ivFeed) == address(0) || !ivFeed.isFresh(s.underlying, s.expiry)) {
            revert MarkUnavailable(seriesId);
        }
        (uint256 spot, uint256 at) = oracle.spot(s.underlying);
        if (at + MAX_SPOT_AGE < block.timestamp) revert MarkUnavailable(seriesId);
        uint256 tte = s.expiry > block.timestamp ? s.expiry - block.timestamp : 0;
        uint256 vol = tte == 0 ? 0 : ivFeed.iv(s.underlying, s.expiry, s.strike, spot);
        (uint256 fair1e8,) = BlackScholes.price(spot, s.strike, tte, vol, s.optType == OptionType.Call);
        uint256 ticks = fair1e8 / 100 / registry.config(s.underlying).tickSize;
        return ticks > type(uint32).max ? type(uint32).max : ticks;
    }
}
