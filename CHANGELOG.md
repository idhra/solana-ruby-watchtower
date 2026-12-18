# Changelog

## 0.2.0 (unreleased)

- New `balances` check: the identity's and the vote account's SOL against
  warning, danger and critical levels set per account in the config. A message
  goes out on every change of level, a reminder on a per-level interval
  (`level_realert_minutes`, default 30 min critical, 2 h danger, 24 h
  warning), and RESOLVED once the balance is above every level.
- New `versions` check: the version the staked identity and each standby key
  advertise in gossip, against the Solana Foundation Delegation Program's
  required versions for the cluster (`sfdp_cluster: mainnet` or `testnet`).
  Danger when the current epoch's requirement is not met, warning ahead of a
  coming epoch that raises it. The client is read from the version number:
  Agave and its forks 1.x–9.x, Frankendancer 0.x, Firedancer 26.x and later.
- The gossip check notes when a node's standby key gossips from an address
  other than the node's configured `ip`, which usually means the node was
  re-addressed and the config is stale. It's informational: one message when
  the addresses change, one when the key is back. The configured ips stay the
  allowlist; nothing is learned from gossip.
- `state_prefix` lets monitors for several validators share one store, such
  as one ActiveRecord table.
- `Runner.new` takes `schedule:` (as `Config#schedule` gives it) in place of
  `votes_every:` and `gossip_every:`. `solana-watchtower run` runs every check
  the config turns on.

## 0.1.1 (2026-11-27)

- The gossip check asks every RPC endpoint and merges their gossip tables. An
  endpoint can answer without error while missing a node, so "not in gossip" is
  now reported only when no endpoint that answered has the node. Before, the
  first endpoint's partial table was trusted and caused a false node-down alert.

## 0.1.0 (unreleased)

First release, extracted from the monitor built for Idhra's mainnet validator pair.

- Checks: vote lag and delinquency, vote-account identity, RPC reachability,
  each node in gossip, staked identity on a known host, staked identity
  advertised by two nodes (possible double-active).
- Alerts once, reminds while failing, reports recovery; an undelivered alert is
  retried on the next run.
- Notifiers: Telegram, webhook (Slack/Discord), log. Optional heartbeat URL.
- State stores: memory, JSON file, ActiveRecord.
- `solana-watchtower` CLI: `run`, `check`, `status`, `notify-test`.
