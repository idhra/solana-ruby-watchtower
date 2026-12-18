# solana-ruby-watchtower

An off-box monitor for a Solana validator, built for **active/standby HA pairs**.

`agave-watchtower` tells you when your vote account goes delinquent. With a
failover pair, that isn't enough. The failover daemon's own alerts fire on a
role change, so they stay silent in the cases that matter most:

- the active node dies and the standby can't take over,
- both nodes end up running the staked identity,
- the failover daemon has lost its RPC and is quietly doing nothing.

This gem watches the validator from the cluster's side, over RPC, from a machine
that is not one of your nodes. It checks the vote account and also the gossip
table, so it can see each node and which identity it's running. It works just
as well for a single node with no standby.

It can also warn before trouble starts: when the identity or vote account runs
low on SOL, and when a node's version falls outside what the Solana Foundation
Delegation Program requires, now or from a coming epoch.

It depends only on the Ruby standard library.

## What it checks

| Check | Every | Alerts when |
|---|---|---|
| `voting` | 30 s | Last vote more than `max_vote_lag_slots` (100) behind the tip, or delinquent, for 2 checks in a row |
| `vote_identity` | 30 s | The vote account points at an identity other than `identity` |
| `rpc:votes`, `rpc:gossip` | each run | Every RPC endpoint failed (4 in a row for votes). "Couldn't ask" is never reported as "down". While one endpoint still answers, there is no alert |
| `node:<name>` | 2 min | A node is missing from gossip, or it's running a key that is neither the staked identity nor its own standby key |
| `staked:gossip` | 2 min | The staked identity is missing from gossip, or it's gossiping from an IP that isn't one of your nodes |
| `staked:location` | 2 min | The staked identity's gossip address flipped between hosts 2+ times in 15 min, which suggests **two nodes running the staked identity** |

Two more checks are optional, turned on by `balances:` and `sfdp_cluster:` in
the config. Their alerts have levels (⚠️ warning, 🚨 danger, 🆘 critical):

| Check | Every | Alerts when |
|---|---|---|
| `balance:identity`, `balance:vote_account` | 5 min | The account's SOL is below a level you set, e.g. warning under 5, critical under 0.83 |
| `version:staked`, `version:<node>` | 10 min | The version the staked identity or a node's standby key runs in gossip fails the [SFDP](https://solana.org/delegation-program) requirement for the current epoch (danger), or for a coming epoch that raises it (warning) |
| `rpc:balances`, `rpc:versions`, `sfdp` | each run | Every RPC endpoint, or the SFDP API, failed. The last requirements fetched are used meanwhile |

The versions check reads the client from the version number, since the clients
number their releases far apart: Agave and its forks (Jito, BAM and others) are
1.x to 9.x, Frankendancer is 0.x and Firedancer is 26.x and later. It needs no
setting for which client a node runs, and it keeps working when a node switches.

A leveled alert is sent whenever the level changes, getting worse or better
(`🚨 DANGER (was WARNING)`, `⚠️ WARNING (was CRITICAL)` after a partial top-up). It is
repeated on that level's interval, `level_realert_minutes` (30 min critical,
2 h danger, 24 h warning), and followed by ✅ RESOLVED once all is well.

A single change of the staked identity's address is a normal role switch. It
gets an informational message, not an alert.

The node IPs in the config are never learned from gossip. They are the
allowlist the checks compare against, and a learned list would accept whatever
address a key turned up at. They can go stale, though. When a node's
standby key gossips from an address other than that node's configured `ip`,
the gossip check sends an informational message (`drift:<name>`), so you
can update the config. It's sent once when the addresses change, and once
when the key is back where the config says. A node that's re-addressed
usually also trips `node:<name>`, since nothing gossips from its old ip; the
drift message tells you where it went.

Every other alert is sent once when the check goes bad. It's repeated every
`realert_minutes` (30) while the check stays bad, and followed by ✅ RESOLVED
when it clears. Each message starts with `[name]`, so one chat can serve
several validators. If the notifier fails, the alert is offered again on the
next run.

## Install

```bash
gem install solana-ruby-watchtower
```

Requires Ruby 3.2 or newer.

## Configure

Copy [`examples/watchtower.yml`](examples/watchtower.yml) and fill it in:

```yaml
name: my-validator
vote_account: <vote account pubkey>
identity: <staked identity pubkey>
nodes:
  node-1: { ip: 203.0.113.10, unstaked_identity: <node-1 standby pubkey> }
  node-2: { ip: 203.0.113.20, unstaked_identity: <node-2 standby pubkey> }
rpc_urls:
  - https://api.mainnet-beta.solana.com
  - https://solana-rpc.publicnode.com
notify:
  telegram:
    bot_token: <%= ENV['TELEGRAM_BOT_TOKEN'] %>
    chat_id: <%= ENV['TELEGRAM_CHAT_ID'] %>
heartbeat_url: https://hc-ping.com/<uuid>
```

- **nodes**: every machine that may run the staked identity, keyed by the IP
  it gossips from. `unstaked_identity` is the key the node runs while it is the
  standby. Leave it out for a single node with no standby.
- **rpc_urls**: list two or more, from different providers. The checks use
  them in two ways:
  - The **vote** and **balances checks** try them in order and stop at the first
    that answers, so put your most reliable endpoint first. Later ones are
    fallbacks for when it errors or times out.
  - The **gossip** and **versions checks** ask every endpoint and merge their
    gossip tables. A node counts as present if any endpoint that answered has
    it, and is reported missing only when none do. Endpoints that fail are
    skipped. The staked identity's address comes from the first endpoint, in
    list order, that has it, so endpoints that disagree don't look like the
    address flipping.

  **Use providers your failover tooling does not use.** If both rely on the
  same provider, one outage or rate limit blinds them together.
- **notify**: `telegram` and/or `webhook` (`url:`, works with Slack and
  Discord incoming webhooks). With neither, alerts are only logged.
- **balances** (optional): levels in SOL for `identity` and/or `vote_account`,
  any of `critical`, `danger` and `warning`, each lower than the next:

  ```yaml
  balances:
    identity:     { warning: 3, danger: 2 }
    vote_account: { warning: 5, danger: 2, critical: 0.83 }
  ```
- **sfdp_cluster** (optional): `mainnet` or `testnet`, to check versions
  against the delegation program's requirements for that cluster. They come
  from `sfdp_url` (the public API at api.solana.org) and are refetched every
  `sfdp_refresh_minutes` (60).
- **state_prefix** (optional): saves every check's state as `<prefix>:<key>`,
  so monitors for several validators can share one store. Alert text is
  unchanged; `name` is what tells the validators apart in a chat.
- **heartbeat_url**: a dead-man's switch such as healthchecks.io, Uptime Kuma or
  Better Stack. It's pinged after every vote check. Without it, a monitor that
  dies takes its alerts down with it.

Intervals and thresholds have defaults; [`examples/watchtower.yml`](examples/watchtower.yml)
lists every one. The intervals are `votes_interval_seconds` (30),
`gossip_interval_seconds` (120), `balances_interval_seconds` (300) and
`versions_interval_seconds` (600).

The file goes through ERB, so secrets can stay in the environment. Every value
is validated at startup; a bad config exits with status 2 and a message.

## Monitoring testnet

The config has no cluster setting. **The cluster you watch is whichever one
`rpc_urls` points at.** If you leave `rpc_urls` out, it defaults to
`https://api.mainnet-beta.solana.com`, so a testnet config without it watches
mainnet. There the testnet vote account doesn't exist, and every vote check
fails. Always set testnet endpoints:

```yaml
name: my-validator-testnet
vote_account: <testnet vote account pubkey>
identity: <testnet staked identity pubkey>
nodes:
  testnet-1: { ip: 203.0.113.30 }        # single node: no unstaked_identity
rpc_urls:
  - https://api.testnet.solana.com
sfdp_cluster: testnet                    # optional: testnet version requirements
state_prefix: testnet                    # only if it shares a store with mainnet
# Testnet halts and restarts more often than mainnet. Ride out about two
# minutes of missed votes, and remind less often.
failures_to_alert: 4
realert_minutes: 120
notify:
  telegram:
    bot_token: <%= ENV['TELEGRAM_BOT_TOKEN'] %>
    chat_id: <%= ENV['TELEGRAM_CHAT_ID'] %>
```

- **`sfdp_cluster` does not pick the cluster.** It only picks which of the
  delegation program's version requirements the versions check uses. Set it to
  `testnet` *and* point `rpc_urls` at testnet. Mixing the two gives wrong results
  and no error.
- **Use testnet keys and IPs throughout.** Testnet has its own vote account,
  identity and (usually) machines. A mainnet pubkey in a testnet config is
  reported as a missing vote account or an unexpected identity.
- **Watching mainnet and testnet together.** On the command line, run one
  process per config file, each with its own `state_file`. In one shared store
  (a Rails table), give the testnet config a `state_prefix`, so its keys don't
  collide with mainnet's. `name` labels the alerts, so both can use one chat.
- **Heartbeat.** A testnet config may leave out `heartbeat_url` when the
  mainnet monitor runs in the same process and pings its own. A separate
  testnet process needs its own, or its death goes unnoticed.

## Run

```bash
solana-watchtower notify-test -c watchtower.yml   # check the alert channel first
solana-watchtower check votes -c watchtower.yml   # one check (votes, gossip, balances, versions)
solana-watchtower run -c watchtower.yml           # every configured check until SIGINT/SIGTERM
solana-watchtower status -c watchtower.yml        # stored state of every check
```

The `run` command keeps each check's state in `state_file` (JSON, written
atomically), so after a restart it neither repeats alerts already sent nor
forgets one that is firing. `-v` logs every check result.

For systemd, see [`examples/solana-watchtower.service`](examples/solana-watchtower.service).
To watch several validators, run one process per config file, each with its own
`state_file`.

**Where to run it:** anywhere except your validator nodes, and ideally not with
the same hosting provider. A small VPS is plenty. Each gossip check downloads
the full cluster node list (about 1.5 MB on mainnet) from every endpoint in
`rpc_urls`, which comes to roughly 1 GB a day per endpoint. The versions check
downloads it too, every 10 minutes, adding about 0.2 GB a day per endpoint.

## Inside a Rails app

If you already run a Rails app with a job scheduler, you can run the checks as
jobs and keep their state in a table.

```ruby
# db/migrate/xxx_create_watchtower_checks.rb
create_table :watchtower_checks do |t|
  t.string   :key, null: false
  t.boolean  :alerting, null: false, default: false
  t.integer  :consecutive_failures, null: false, default: 0
  t.datetime :failing_since
  t.datetime :last_alerted_at
  t.datetime :last_checked_at
  t.text     :last_message
  t.jsonb    :data, null: false, default: {}
  t.timestamps
end
add_index :watchtower_checks, :key, unique: true
```

```ruby
# app/models/watchtower_check.rb
class WatchtowerCheck < ApplicationRecord; end

# app/jobs/watchtower_job.rb
class WatchtowerJob < ApplicationJob
  queue_as :watchtower
  # Solid Queue: drop a run that would overlap the previous one.
  limits_concurrency to: 1, key: ->(check) { "watchtower-#{check}" }, on_conflict: :discard

  def perform(check)
    Solana::Ruby::Watchtower::Monitor.new(
      Solana::Ruby::Watchtower::Config.load(Rails.root.join('config/watchtower.yml')),
      store:  Solana::Ruby::Watchtower::Stores::ActiveRecordStore.new(WatchtowerCheck),
      logger: Rails.logger
    ).run(check)
  end
end
```

```yaml
# config/recurring.yml (Solid Queue)
production:
  watchtower_votes:
    class: WatchtowerJob
    args: [ 'votes' ]
    schedule: every 30 seconds
  watchtower_gossip:
    class: WatchtowerJob
    args: [ 'gossip' ]
    schedule: every 2 minutes
  # With balances: and sfdp_cluster: in the config.
  watchtower_balances:
    class: WatchtowerJob
    args: [ 'balances' ]
    schedule: every 5 minutes
  watchtower_versions:
    class: WatchtowerJob
    args: [ 'versions' ]
    schedule: every 10 minutes
```

To watch several validators from one app, give each its own config file and a
`state_prefix`, so their states can share the table, and pass the job which one
to load:

```ruby
CONFIGS = { 'mainnet' => 'config/watchtower.yml', 'testnet' => 'config/watchtower_testnet.yml' }.freeze

# Each network on its own queue (see below).
queue_as { arguments.second == 'testnet' ? :watchtower_testnet : :watchtower }
limits_concurrency to: 1, key: ->(check, network = 'mainnet') { "watchtower-#{network}-#{check}" }, on_conflict: :discard

def perform(check, network = 'mainnet')
  Solana::Ruby::Watchtower::Monitor.new(
    Solana::Ruby::Watchtower::Config.load(Rails.root.join(CONFIGS.fetch(network))),
    store:  Solana::Ruby::Watchtower::Stores::ActiveRecordStore.new(WatchtowerCheck),
    logger: Rails.logger
  ).run(check)
end
```

Schedule each testnet check with the network as its second argument, on the
testnet queue. The mainnet entries above stay as they are, because `network`
defaults to `'mainnet'`:

```yaml
# config/recurring.yml, next to the mainnet entries
  watchtower_testnet_votes:
    class: WatchtowerJob
    args: [ 'votes', 'testnet' ]
    queue: watchtower_testnet
    schedule: every 30 seconds
  watchtower_testnet_gossip:
    class: WatchtowerJob
    args: [ 'gossip', 'testnet' ]
    queue: watchtower_testnet
    schedule: every 2 minutes
  # Add 'balances' and 'versions' the same way if the testnet config sets
  # balances: and sfdp_cluster:.
```

With Solid Queue, give each queue its own worker thread in
`config/queue.yml`, so a slow endpoint for one validator never delays the
checks of another. Testnet's public RPC is often the slow one.

A failing job never pings the heartbeat, so a crash loop is caught by the
heartbeat service the same way a dead process is.

## Limits

- **Double-active detection is a heuristic.** Gossip keeps one address per
  identity, the one pushed most recently. Two nodes holding the staked identity
  make that address flip, and the monitor sees it at its 2-minute sampling. A
  real failover followed by a failback within the window looks the same, and
  is worth hearing about anyway.
- **Gossip liveness is weak for the staked node.** The cluster keeps a staked
  identity's gossip entry for a long time after the node goes quiet. A dead
  active node is caught by the `voting` check, not by `node:<name>`. Standby
  (unstaked) entries expire quickly, so a dead standby is caught by gossip.
- **An RPC endpoint's gossip table can be incomplete.** Each RPC node keeps
  its own copy of the table, and some have been seen missing a live node for
  hours while answering without error. Load-balanced providers can route you
  to a different server depending on where you connect from, so a node can be
  missing from the monitor's view and not from yours. This is why the gossip
  check merges every endpoint's table: with a single endpoint, such a gap
  causes a false `node:<name>` alert.
- **Versions are what gossip says.** The check trusts the version string a node
  advertises. A node that reports a placeholder such as `9.9.99` is read as
  Agave and passes. A standby key's version is checked only while that node is
  the standby; while it runs the staked identity, `version:staked` covers it.
- **Coming epochs are only as far ahead as the SFDP API lists.** That is
  usually a few epochs. The estimate of when one starts assumes 400 ms slots.
- **Balance levels are fixed amounts.** They don't follow the cost of an
  epoch's VAT or fees, so revisit them when those change.
- **Public RPC rate-limits by IP.** On shared hosting egress you may see
  `rpc:*` alerts. Add a second endpoint to `rpc_urls`.

## Development

```bash
bundle install
bundle exec rspec
```

## License

MIT. See [LICENSE](LICENSE).
