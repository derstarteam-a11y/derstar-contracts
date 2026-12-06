# Notes for auditors

Trust assumptions and known behaviour, so review time goes to what is not already known.

## Roles and trust

- **Admin** (mainnet: 2-of-3 Safe behind a 48 h timelock) changes parameters only within bounds set in code. It cannot move user funds or upgrade contracts (no proxies).
- **Guardian** can pause new trades. Withdrawals of free funds, order cancellation, settlement and payouts stay open during a pause.
- **Keeper** holds two roles: series listing (SeriesRegistry) and volatility publication (IvFeed). IvFeed bounds every value and every step (5%–300%, ATM change ≤ 30% per update, at most one update per expiry per `minInterval` (60 s) so a stolen publisher key cannot chain capped steps, |skew| ≤ 3, |curv| ≤ 30, stale after 15 min). The smile is the protocol's main offchain trust point.
- **EXECUTOR_ROLE** on OrderBook is granted only to StopOrders. `takeFor` trades on behalf of a stop's owner: it can spend the owner's USDC allowance to Clearing for a buy-back, bounded by the owner's own limit price and position size.
- **API wallets (AgentRegistry).** An account names agent keys with an expiry (`setAgent`, 0 revokes). An agent trades as the account through `OrderBook.execAs(account, calls)`, which delegatecalls the book's own functions with the acting account held in transient storage (`_sender()`), and through `StopOrders.placeAs` / `cancel`. Trading as the account includes taking liquidity, so a buy can spend the account's USDC allowance to Clearing, as for any taker. An agent cannot withdraw from Clearing, transfer option tokens, name other agents or use roles (role checks still see `msg.sender`). A leaked agent key can therefore lose money through bad trades (for example against the attacker's own orders) but cannot move funds out directly. `execAs` cannot nest, and the acting account is cleared at the end of each batch.

## Oracles

- Spot reads accept Chainlink prices up to `maxSpotAge` (26 h) old. Chainlink BTC/USD and ETH/USD on Arbitrum update on deviation with a 24 h heartbeat, so an old timestamp normally means the price has not moved past the deviation threshold.
- API3 fallback samples use the same age bound for the same reason (deviation-triggered dAPI with a 24 h heartbeat). A tighter bound would reject valid samples in calm markets and leave the fallback unusable.
- Settlement uses a time-weighted Chainlink TWAP over the 30 minutes before expiry, independent of who calls settlement or when. Order of fallbacks: Chainlink TWAP, API3 average (≥ 5 samples, only when Chainlink has not updated since the window began and 1 h after expiry), first price after a sequencer outage plus grace, governance price after 72 h through the timelock.

## Protocol vaults

- Vaults quote Black–Scholes fair value from Chainlink spot and the IvFeed smile, plus a spread (5%) and a utilisation markup. Quotes can lag the market by up to one Chainlink update and one smile update (3 min); fast moves can let takers trade against a stale quote. Mitigation is operational: per-trade and per-series limits, the per-expiry cap, and spread settings.
- Utilisation markup: `utilBps * util^2`, where util after the trade is the higher of the series' open interest against `maxOIPerSeries` and the share of the vault's capital in use (`capitalAtRoll` minus free collateral, plus this trade's collateral). `capitalAtRoll` is set at each roll (free plus collateral locked in open expiries) and grows with `donateUsdc` in the put vault and with `donateAsset` (admin gift of the vault's own asset, no shares minted) in any vault. It is an estimate between rolls: premiums a put vault earns lower the measured use, losses settled mid-epoch raise it.
- Stale vol (no smile update for the expiry in 15 min, e.g. the keeper is behind or the two venues disagree): the vault takes no new positions but still quotes a taker who closes what they hold, `quote(seriesId, side, lots, taker)` capped by `Clearing.openLots` (their long when the vault buys, their short when it sells), at the last published smile with twice the spread, for up to `MAX_STALE_AGE` (6 h) after that smile (`IvFeed.freshness`). Spot must still be fresh. `fillResting` and quotes for the zero address never use a stale vol. Added after the Dec 4 2026 testnet dump, when BTC vols went stale for up to 45 min and holders could not close.
- `fillResting(seriesId, side, lots)` (anyone may call; a keeper does) lets a vault take resting orders its current quote for `lots` reaches, through `OrderBook.takeFor`: each vault holds EXECUTOR_ROLE on the book and only ever passes itself as the taker. Orders fill at their own prices; the vault pays the taker fee. Clearing settles a vault taker from its free balance (`_netTransfer`), never from a wallet.
- Vaults do not hedge delta. Covered calls and cash-secured puts carry the usual directional risk for depositors.

## Known limitations

- OrderBook, Clearing and ProtocolVault are close to the 24 KB code size limit (about 0.16 KB, 0.45 KB and 0.14 KB of headroom).
- Clearing accepts deposits only in USDC and in the collateral tokens of configured underlyings (WBTC, WETH). Fee-on-transfer and rebasing tokens are not supported and are not configured.
- Static analysis: Slither and Aderyn high findings were reviewed; the remaining ones are false positives (calls to the protocol's own contracts under `nonReentrant`, guarded casts, and library code in OpenZeppelin and Solady).
