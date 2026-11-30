# Range Breakout EA

**A MetaTrader 5 Expert Advisor that trades the opening-range breakout on the Nasdaq 100 (US100 / NAS100).**

It builds a price range right after the New York open, waits for a breakout, enters with risk-based position sizing, and manages the trade with a multi-phase trailing stop. Everything runs on its own, including the forced close at the end of the day.

![MQL5](https://img.shields.io/badge/MQL5-MetaTrader%205-blue)
![timeframe](https://img.shields.io/badge/timeframe-M1-lightgrey)
![license](https://img.shields.io/badge/license-MIT-lightgrey)

---

## Strategy

1. **Build the range:** track the high and low during a configurable window after the **New York open**.
2. **Detect the breakout:** price leaves the range above the high (long) or below the low (short).
3. **Enter:** using one of three entry modes (see below), max one trade per day.
4. **Manage:** stop loss at the opposite side of the range, then a phased trailing stop locks in profit.
5. **Close:** any open position is closed at a configurable time **before the New York close**, with retries if the broker rejects the order.

```mermaid
flowchart LR
    A["Range window starts"] --> B["Range ready"]
    B --> C{"Breakout?"}
    C -->|yes| D{"EMA / ATR filters"}
    D -->|pass| E["Open trade with risk-based size"]
    E --> F["Phased trailing: BE, lock, trail"]
    F --> G["Forced close"]
    C -->|no| G
    D -->|fail| G
```

## Features

### Three entry modes
| Mode | Behavior |
|---|---|
| `ENTRY_CLOSE` | Enter when a candle **closes** outside the range |
| `ENTRY_WICK` | Enter as soon as a wick **touches** the level |
| `ENTRY_RETEST` | Wait for a breakout, a **pullback** into the range, and a second breakout (implemented as a state machine with a timeout) |

### Risk management
Position size priority: **fixed lots → fixed USD risk → % of balance**. Lot size is computed from the stop distance and the symbol's tick value, then normalized to the broker's volume step and limits.

### Multi-phase trailing stop
Measured as a % of the distance from entry to a virtual 1:1 target:

| Phase | Trigger (default) | Action |
|---|---|---|
| 0 → 1 | Price reaches 50% | Move SL to **breakeven** |
| 1 → 2 | Price reaches 100% | **Lock** SL at 80% of the move |
| 3 | Every further step | **Trail** the SL behind price |

An optional **dynamic SL** can move the stop before breakeven, either proportionally to price or as a one-time jump.

### Filters
Optional **EMA trend filter** (only trade in the direction of the trend) and **ATR volatility filter** (skip low-volatility days).

### Broker-agnostic schedule
All times are set in **New York time** and converted to the broker's server time with a single offset input, so the EA works with any broker's time zone.

### On-chart panel
Draws the range levels and entry/SL/TP lines, and shows the current trailing phase and the EA's status in real time.

### Data export
At the end of a backtest the EA writes four CSV files (to MT5's common `Files` folder) for analysis in Python or Excel:

| File | Content |
|---|---|
| `*_Metrics.csv` | Net profit, profit factor, Sharpe, drawdown, win rate, streaks |
| `*_Trades.csv` | Every trade with time, profit and running balance |
| `*_DailyPnL.csv` | Profit and trade count per day |
| `*_BalanceCurve.csv` | Balance after each trade |

## Backtest results

![Backtest results](docs/backtest.png)

| Metric | Value |
|---|---|
| Total trades | 1,330 |
| Win rate | 55.3% |
| Profit factor | 1.25 |
| Recovery factor | 7.32 |
| Max equity drawdown | 14.0% |
| History quality | 99% |

**Test setup**

- **Period:** January 1, 2020 to December 31, 2025 (6 years)
- **Initial balance:** $10,000
- **Data:** Tickmill real tick data (99% history quality), US100, M1, MetaTrader 5 Strategy Tester
- **Costs:** the backtest includes the broker's real spreads and commissions

*These results use my private optimized settings, not the generic defaults in this repository.*

## Installation

1. Copy `src/RangeBreakout_US100.mq5` into your MT5 data folder: **File → Open Data Folder → MQL5 → Experts**.
2. Open it in MetaEditor and compile it (`F7`).
3. Attach it to a **US100 / NAS100 M1** chart, or run it in the **Strategy Tester**.
4. Set `InpBrokerOffsetHrs` to the difference between your broker's server time and New York time (for example, 7 for a UTC+3 broker during US daylight time).

> **Note:** the parameter defaults in this repository are generic starting values, **not optimized settings**. Backtest and tune them for your own broker and conditions.

## Version history

The full changelog lives in the header of the source file. Highlights:

- **v1.00:** initial release
- **v1.30:** time-zone offset, three entry modes, retest state machine
- **v1.31:** fixed a critical lot-size calculation bug (double division)
- **v1.32–1.35:** phased trailing stop, configurable thresholds, robust forced close, dynamic pre-breakeven SL
- **v1.40:** on-chart GUI panel

## Notes

Code comments are in Spanish, my native language. The README is in English.

## Disclaimer

This project is for **educational purposes only**. Trading leveraged instruments carries a high risk of loss. Past performance in backtests does not guarantee future results. Use it at your own risk.

## License

MIT
