// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {console2} from "forge-std/Script.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {HandoffGovernance} from "./HandoffGovernance.s.sol";
import {SeriesRegistry} from "../src/core/SeriesRegistry.sol";
import {OptionToken} from "../src/core/OptionToken.sol";
import {OracleAdapter} from "../src/core/OracleAdapter.sol";
import {IvFeed} from "../src/core/IvFeed.sol";
import {Clearing} from "../src/core/Clearing.sol";
import {OrderBook} from "../src/core/OrderBook.sol";
import {ProtocolVault} from "../src/core/ProtocolVault.sol";
import {StopOrders} from "../src/core/StopOrders.sol";
import {AgentRegistry} from "../src/core/AgentRegistry.sol";
import {FeeCollector} from "../src/core/FeeCollector.sol";
import {IOrderBook} from "../src/interfaces/IOrderBook.sol";
import {IIvFeed} from "../src/interfaces/IIvFeed.sol";
import {IClearing} from "../src/interfaces/IClearing.sol";
import {ISeriesRegistry} from "../src/interfaces/ISeriesRegistry.sol";
import {IOracleAdapter} from "../src/interfaces/IOracleAdapter.sol";
import {AggregatorV3Interface} from "../src/interfaces/AggregatorV3Interface.sol";
import {IApi3ReaderProxy} from "../src/interfaces/IApi3ReaderProxy.sol";
import {UnderlyingConfig, OptionType} from "../src/types/DerstarTypes.sol";

/// @notice Mainnet deploy (Arbitrum One) in one broadcast: the protocol on real tokens and Chainlink,
/// then every admin role handed to a Timelock owned by the team Safe (HandoffGovernance). When it
/// ends the deployer holds no role at all. Nothing from the testnet is deployed: no test tokens, no
/// faucets, no invite list, no mock feeds, no seeded or donated vault funds.
///
/// Every address comes from the environment and is checked before anything is sent (code exists,
/// token decimals, feed decimals, keeper is not the deployer), so a typo stops the script instead
/// of deploying a protocol on a wrong token.
///
/// Env (all required unless marked): PRIVATE_KEY (deployer, a fresh wallet), KEEPER (keeper wallet:
/// series listing and IV publishing, its own key, not the deployer), SAFE (deployed Safe, 2-of-3),
/// USDC / WBTC / WETH (token addresses), BTC_FEED / ETH_FEED (Chainlink BTC/USD, ETH/USD),
/// SEQUENCER_FEED (Chainlink L2 sequencer uptime feed), BTC_API3 / ETH_API3 (optional backup
/// oracle), TIMELOCK_DELAY (optional, seconds, default 48 h), EXPECT_CHAIN_ID (optional, default
/// 42161), WRITE_DEPLOYMENT (optional, default true: writes deployments/<chainId>.json).
///
/// Run: forge script script/DeployMainnet.s.sol --rpc-url <arbitrum> --broadcast --slow, after a
/// dry run without --broadcast. Vault risk limits start at the contract defaults; the Safe tunes
/// them through the Timelock.
contract DeployMainnet is HandoffGovernance {
    struct Env {
        address deployer;
        address keeper;
        address safe;
        address usdc;
        address wbtc;
        address weth;
        address btcFeed;
        address ethFeed;
        address sequencerFeed;
        address btcApi3;
        address ethApi3;
        uint256 delay;
    }

    struct Deployed {
        SeriesRegistry registry;
        OptionToken token;
        OracleAdapter oracle;
        IvFeed ivFeed;
        Clearing clearing;
        AgentRegistry agents;
        OrderBook book;
        StopOrders stops;
        ProtocolVault btcCalls;
        ProtocolVault ethCalls;
        ProtocolVault puts;
        TimelockController timelock;
        FeeCollector collector;
    }

    function run() external override {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        Env memory e = readEnv(vm.addr(pk));
        check(e);
        vm.startBroadcast(pk);
        Deployed memory d = deploy(e);
        vm.stopBroadcast();
        _log(d);
        if (vm.envOr("WRITE_DEPLOYMENT", true)) _write(e, d);
    }

    function readEnv(address deployer) public view returns (Env memory e) {
        e.deployer = deployer;
        e.keeper = vm.envAddress("KEEPER");
        e.safe = vm.envAddress("SAFE");
        e.usdc = vm.envAddress("USDC");
        e.wbtc = vm.envAddress("WBTC");
        e.weth = vm.envAddress("WETH");
        e.btcFeed = vm.envAddress("BTC_FEED");
        e.ethFeed = vm.envAddress("ETH_FEED");
        e.sequencerFeed = vm.envAddress("SEQUENCER_FEED");
        e.btcApi3 = vm.envOr("BTC_API3", address(0));
        e.ethApi3 = vm.envOr("ETH_API3", address(0));
        e.delay = vm.envOr("TIMELOCK_DELAY", uint256(48 hours));
    }

    /// @notice Stops before any transaction if an address or setting looks wrong.
    function check(Env memory e) public view {
        require(block.chainid == vm.envOr("EXPECT_CHAIN_ID", uint256(42161)), "wrong chain");
        require(e.keeper != address(0) && e.keeper != e.deployer && e.keeper != e.safe, "KEEPER: own wallet");
        require(e.safe.code.length > 0, "SAFE must be a deployed multisig");
        require(e.delay >= 24 hours, "TIMELOCK_DELAY below 24 h");
        _token(e.usdc, 6, "USDC");
        _token(e.wbtc, 8, "WBTC");
        _token(e.weth, 18, "WETH");
        _feed(e.btcFeed, "BTC_FEED");
        _feed(e.ethFeed, "ETH_FEED");
        require(e.sequencerFeed.code.length > 0, "SEQUENCER_FEED: no contract");
        require(e.btcApi3 == address(0) || e.btcApi3.code.length > 0, "BTC_API3: no contract");
        require(e.ethApi3 == address(0) || e.ethApi3.code.length > 0, "ETH_API3: no contract");
    }

    /// @notice Deploys, wires and hands off. Public so tests can run it under a prank.
    function deploy(Env memory e) public returns (Deployed memory d) {
        _core(e, d);
        d.btcCalls = _vault(e, d, "Derstar BTC Call Vault", "dvBTCc", e.wbtc, OptionType.Call, 0);
        d.ethCalls = _vault(e, d, "Derstar ETH Call Vault", "dvETHc", e.weth, OptionType.Call, 1);
        d.puts = _vault(e, d, "Derstar Put Vault", "dvPUT", e.usdc, OptionType.Put, 0);
        d.puts.setServes(1, true);
        d.book.setVaultFor(1, uint8(OptionType.Put), address(d.puts));

        Addrs memory a;
        a.registry = address(d.registry);
        a.oracle = address(d.oracle);
        a.ivFeed = address(d.ivFeed);
        a.clearing = address(d.clearing);
        a.orderBook = address(d.book);
        a.vaults = [address(d.btcCalls), address(d.ethCalls), address(d.puts)];
        (d.timelock, d.collector) = handoff(a, e.deployer, e.safe, e.delay);
    }

    function _core(Env memory e, Deployed memory d) internal {
        // Friday calendar (no demo interval), listings up to 75 days out.
        d.registry = new SeriesRegistry(e.deployer, e.usdc, 0, 75 days);
        d.registry.setUnderlying(0, "BTC", UnderlyingConfig(e.wbtc, 8, e.btcFeed, 100, 5e6, 2000, 21, true));
        d.registry.setUnderlying(1, "ETH", UnderlyingConfig(e.weth, 18, e.ethFeed, 10, 5e5, 100, 21, true));
        d.registry.grantRole(d.registry.SERIES_ROLE(), e.keeper);
        d.token = new OptionToken(d.registry);

        d.oracle = new OracleAdapter(e.deployer, d.registry, AggregatorV3Interface(e.sequencerFeed));
        if (e.btcApi3 != address(0)) d.oracle.setBackupFeed(0, IApi3ReaderProxy(e.btcApi3));
        if (e.ethApi3 != address(0)) d.oracle.setBackupFeed(1, IApi3ReaderProxy(e.ethApi3));

        d.ivFeed = new IvFeed(e.deployer, e.keeper);
        // Fees go to the deployer only until the handoff routes them to the FeeCollector.
        d.clearing = new Clearing(e.deployer, d.registry, d.token, d.oracle, e.deployer);
        d.agents = new AgentRegistry();
        d.book = new OrderBook(e.deployer, d.registry, d.clearing, d.agents);
        d.registry.setClearing(address(d.clearing));
        d.token.setClearing(address(d.clearing));
        d.clearing.setOrderBook(address(d.book));
        d.book.setVolPricing(d.oracle, 2 hours, 64);
        d.stops = new StopOrders(IOrderBook(address(d.book)), d.clearing, d.registry, IIvFeed(address(d.ivFeed)));
        d.book.grantRole(d.book.EXECUTOR_ROLE(), address(d.stops));
        // API wallets: price band around the model price and daily limit need the book, stops and pricing.
        d.agents.init(address(d.book), address(d.stops), d.registry, d.oracle, d.ivFeed);
    }

    function _vault(
        Env memory e,
        Deployed memory d,
        string memory name,
        string memory symbol,
        address asset,
        OptionType optType,
        uint8 underlying
    ) internal returns (ProtocolVault v) {
        v = new ProtocolVault(
            name,
            symbol,
            e.deployer,
            IClearing(address(d.clearing)),
            ISeriesRegistry(address(d.registry)),
            IOracleAdapter(address(d.oracle)),
            d.ivFeed,
            asset,
            optType,
            underlying
        );
        v.setServes(underlying, true);
        d.clearing.setVault(address(v), true);
        d.book.setVaultFor(underlying, uint8(optType), address(v));
        // fillResting: the vault takes resting orders its quote reaches, through OrderBook.takeFor.
        d.book.grantRole(d.book.EXECUTOR_ROLE(), address(v));
    }

    function _token(address t, uint8 dec, string memory what) internal view {
        require(t.code.length > 0, string.concat(what, ": no contract"));
        require(IERC20Metadata(t).decimals() == dec, string.concat(what, ": wrong decimals"));
    }

    function _feed(address f, string memory what) internal view {
        require(f.code.length > 0, string.concat(what, ": no contract"));
        require(AggregatorV3Interface(f).decimals() == 8, string.concat(what, ": not an 8-decimal USD feed"));
        (, int256 answer,,,) = AggregatorV3Interface(f).latestRoundData();
        require(answer > 0, string.concat(what, ": no price"));
    }

    function _write(Env memory e, Deployed memory d) internal {
        string memory k = "deployment";
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeAddress(k, "usdc", e.usdc);
        vm.serializeAddress(k, "wbtc", e.wbtc);
        vm.serializeAddress(k, "weth", e.weth);
        vm.serializeAddress(k, "access", address(0));
        vm.serializeAddress(k, "btcFeed", e.btcFeed);
        vm.serializeAddress(k, "ethFeed", e.ethFeed);
        vm.serializeBool(k, "mockFeeds", false);
        vm.serializeAddress(k, "registry", address(d.registry));
        vm.serializeAddress(k, "optionToken", address(d.token));
        vm.serializeAddress(k, "oracle", address(d.oracle));
        vm.serializeAddress(k, "ivFeed", address(d.ivFeed));
        vm.serializeAddress(k, "clearing", address(d.clearing));
        vm.serializeAddress(k, "orderBook", address(d.book));
        vm.serializeAddress(k, "agentRegistry", address(d.agents));
        vm.serializeAddress(k, "stopOrders", address(d.stops));
        vm.serializeAddress(k, "vaultBtcCalls", address(d.btcCalls));
        vm.serializeAddress(k, "vaultEthCalls", address(d.ethCalls));
        vm.serializeAddress(k, "vaultPuts", address(d.puts));
        vm.serializeAddress(k, "timelock", address(d.timelock));
        vm.serializeAddress(k, "feeCollector", address(d.collector));
        string memory json = vm.serializeUint(k, "demoInterval", 0);
        vm.createDir("deployments", true);
        vm.writeJson(json, string.concat("deployments/", vm.toString(block.chainid), ".json"));
    }

    function _log(Deployed memory d) internal pure {
        console2.log("SeriesRegistry", address(d.registry));
        console2.log("OptionToken", address(d.token));
        console2.log("OracleAdapter", address(d.oracle));
        console2.log("IvFeed", address(d.ivFeed));
        console2.log("Clearing", address(d.clearing));
        console2.log("AgentRegistry", address(d.agents));
        console2.log("OrderBook", address(d.book));
        console2.log("StopOrders", address(d.stops));
        console2.log("Vault BTC calls", address(d.btcCalls));
        console2.log("Vault ETH calls", address(d.ethCalls));
        console2.log("Vault puts", address(d.puts));
        console2.log("TimelockController", address(d.timelock));
        console2.log("FeeCollector", address(d.collector));
    }
}
