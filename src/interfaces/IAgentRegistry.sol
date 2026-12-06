// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {Side} from "../types/DerstarTypes.sol";

/// @notice API wallets: keys an account lets trade for it, each until a set time, within a price
/// band around the model price and a daily limit.
interface IAgentRegistry {
    event AgentSet(address indexed account, address indexed agent, uint64 validUntil);
    event AgentLimitsSet(address indexed account, address indexed agent, uint16 bandBps, uint128 dailyLimit);

    error InvalidAgent(address agent);
    error InvalidExpiry(uint64 validUntil);
    error InvalidLimits(uint16 bandBps, uint128 dailyLimit);
    error NotCaller(address caller);
    error AlreadyInitialized();
    error MarkUnavailable(uint256 seriesId);
    error PriceOutOfBand(uint256 seriesId, uint32 priceTicks, uint256 markTicks);
    error DailyLimitExceeded(address account, address agent, uint256 used, uint256 limit);

    function setAgent(address agent, uint64 validUntil) external;
    function setAgent(address agent, uint64 validUntil, uint16 bandBps, uint128 dailyLimit) external;
    function agentUntil(address account, address agent) external view returns (uint64);
    function isAgent(address account, address agent) external view returns (bool);
    function use(address account, address agent, uint256 seriesId, Side side, uint32 priceTicks, uint64 lots) external;
    function useStop(
        address account,
        address agent,
        uint256 seriesId,
        Side side,
        uint32 limitTicks,
        uint64 lots,
        uint32 triggerTicks
    ) external;
}
