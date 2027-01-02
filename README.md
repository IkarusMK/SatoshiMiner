<p align="center">
  <img src="assets/icon.png" width="128" alt="SatoshiMiner app icon">
</p>

<h1 align="center">SatoshiMiner</h1>

<p align="center"><b>A tiny Bitcoin lottery miner for your MacBook that puts the Mac first.</b></p>

<p align="center">
  <a href="LICENSE"><img alt="License: Apache 2.0" src="https://img.shields.io/badge/license-Apache_2.0-f7931a"></a>
  <img alt="macOS 14 or later" src="https://img.shields.io/badge/macOS-14%2B-f7931a">
  <img alt="Apple silicon" src="https://img.shields.io/badge/Apple-silicon-f7931a">
  <a href="https://buymeacoffee.com/ikarusmk"><img alt="Buy me a coffee" src="https://img.shields.io/badge/Buy_me_a_coffee-ikarusmk-fbbf24?logo=buymeacoffee&logoColor=black"></a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/panel-dark.png">
    <img src="assets/panel-light.png" width="320" alt="The menu bar panel while mining, with example values">
  </picture>
</p>

SatoshiMiner lives in the menu bar. It mines on your own pool while nobody uses
the Mac and stops as soon as you touch it. English and German.

> [!IMPORTANT]
> **This is a lottery ticket, not an income.** A MacBook mining around the
> clock for a whole year at the gentle level has a chance of roughly
> 1 in 80 million of finding a block (network at 985 EH/s, January 2027). You will
> almost certainly never find one, and you pay for the electricity. Run it
> because it is fun to take part.

## Protecting the Mac comes first

The goal is not the highest hash rate. The goal is to play the lottery without
wearing out the hardware or getting in your way. These limits apply in every
mode and deliberately **cannot be turned off**:

- mines on mains power only, and only with the battery at 80 % or more
- pauses at 35 °C battery temperature, resumes at 32 °C
- pauses when macOS reports thermal pressure, and in Low Power Mode
- does not mine at all if the battery temperature cannot be read

The limits are in [`IdlePolicy.swift`](Sources/MinerCore/IdlePolicy.swift).
They lower the risk, they do not remove it. Any sustained load causes heat and
wear. There is no warranty; you run this at your own risk.

## What we measured

MacBook Pro 14" with M4 (10 GPU cores, 4 performance and 6 efficiency cores),
macOS 27.3, on mains power, battery at 100 %, display off:

| Level | Hash rate | Whole Mac | Chip, hottest | Battery | Measured for |
|---|---|---|---|---|---|
| Idle, not mining | – | 1 W | – | – | 3 s |
| **Gentle** (default) | 238 MH/s | 6 W | 46 °C | 26 °C | 3 min |
| Balanced | 290 MH/s | 10 W | 51 °C | 26 °C | 3 min |
| Full | 515 MH/s | 28 W | 67 °C, still rising | 26 °C | 1 min |

These are short runs on one machine. Yours will differ with chip, room
temperature and whatever else is running. Runs over several hours have not been
measured. We recommend **Gentle**.

For comparison: a small dedicated miner such as a Bitaxe Gamma does about
1,200,000 MH/s. If you care about the odds, that is the better tool.

## How it gets there

- **Low clock instead of short sprints:** at Gentle and Balanced, the GPU gets a
  small, equal portion of work every 2 ms. macOS then picks a low clock and
  voltage, where a hash costs less than half the energy. Version 1.6 worked in
  50 ms sprints at the highest clock: 113 MH/s at Gentle and 149 MH/s at
  Balanced, measured side by side with 1.7.
- **GPU:** hashes four block headers at once that differ only in their version
  bits (version rolling, BIP 310/320), so part of the work is done once instead
  of four times. About 13 % faster. Falls back to one header at a time if the
  pool does not support it.
- **Efficiency cores:** use the SHA-256 instructions of the processor. About
  56 MH/s for hardly any extra power.
- **Performance cores stay out of it.** They add about 125 MH/s for about 16 W.
  The GPU does about twice as much per watt.
- **Every hit is recomputed** with Apple's CryptoKit before it goes to the pool.

## Requirements

- a MacBook with Apple silicon and macOS 14 or later. Developed and tested on
  one M4 with macOS 27.3 only. Macs without a battery do not mine, because the
  protection relies on the battery sensor.
- a mining pool **you trust**, ideally your own, see *Your pool* below.
- a Bitcoin address. It is only used as the payout address. The app never asks
  for a private key or seed phrase. If anything does, it is not this app.

## Your pool

- **Stratum V2:** enter host, port and the pool's key, or paste the complete address
  `stratum2+tcp://host:port/key` into the host field. The connection is
  encrypted, and the miner refuses any pool that cannot prove it owns the key.
  It never falls back to V1 by itself. This is what
  [SatoshiCortex](https://github.com/IkarusMK/satoshicortex) speaks from version
  2.0.0 on (port 3335). Tested with the official
  [SRI pool](https://github.com/stratum-mining/sv2-apps) 0.10.0 on regtest, not
  yet with a pool on mainnet.
- **Stratum V1:** enter host and port, leave the key empty. Tested with the pool in
  SatoshiCortex up to 1.12.0. The connection is not encrypted, so use it in your
  home network.
- **The reward:** with V2, the miner looks into every job and stops if less than
  90 % of a block would go to your address. V1 pools are trusted on this.
  Pools that pay out shares instead of whole blocks therefore do not work
  with V2.

## Build and install

There is no ready-made download yet. With Xcode installed:

```bash
git clone https://github.com/IkarusMK/SatoshiMiner.git
cd SatoshiMiner
tools/build-app.sh
```

Open `build/SatoshiMiner.dmg`, drag the app to Applications, start it and enter
your pool and address. The Bitcoin sign in the menu bar is an outline while
waiting and filled while mining.

To update, run `git pull` and `tools/build-app.sh` again, quit the app and replace
the one in Applications. Your settings stay.

The Mac has to be awake to mine; the display may turn off. While mining, the app
keeps the Mac awake. In sleep or with the lid closed, nothing runs. If an app
keeps the display awake, such as a film or a video call, the miner waits.

## Measure and test

```bash
swift test
swift run -c release miner-cli bench gentle 60
```

`tools/e2e/test_e2e.py` runs the miner against the real pool service and Bitcoin
Core on regtest. It needs `PYTHONPATH` with `app/backend` and
`app/backend/tests` from SatoshiCortex, plus `MINER_CLI`, `SATCORTEX_BITCOIND`
and `SATCORTEX_POOL_ORDNER` (see `test_mining_stapel.py` there).

`tools/e2e/test_v2_e2e.py` does the same with the official Stratum V2 pool. It
needs `MINER_CLI`, `BITCOIN_DIR` (Bitcoin Core 32) and `POOL_SV2`.

## Have a NerdMiner V2?

[SatoshiNerd](https://github.com/IkarusMK/SatoshiNerd) is our firmware for it. It
mines on the same Stratum V2 pool.

## Support

If it makes you smile when the symbol turns solid orange, a coffee is always
welcome. There is no fee and no developer share in the code: whatever you find
goes to your address.

<p>
  <a href="https://buymeacoffee.com/ikarusmk"><img alt="Buy me a coffee"
     src="https://cdn.buymeacoffee.com/buttons/v2/default-yellow.png" height="48"></a>
</p>

## License

Apache-2.0 — see [LICENSE](LICENSE). `Sources/CSecp256k1` contains files from
[bitcoin-core/secp256k1](https://github.com/bitcoin-core/secp256k1) under the MIT
license. Not affiliated with Apple or the Bitcoin
project.
