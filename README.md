# flash

Instant code reloads for MIT staging boxes (Rails 5.2 + webpack 4 on Elastic Beanstalk). Push a branch or your
uncommitted working tree and it is live on the box in about 1–3 seconds: no build, no deploy pipeline, usually no
restart. Staging only; production is never touched.

```
flash use master        # latest master on the box            ~3 s, ~1 MB sent for 50 new commits
flash sync              # your working tree, even uncommitted  ~1.3 s, a few KB
flash rails 'User.count'  # Ruby in the pre-booted app         ~0.6–1.3 s
```

## How it works

- **Code travels from you, not GitHub.** The box is a local git store with no remote and no GitHub credentials.
  The CLI asks which commits the box holds, then sends a thin pack (only objects it lacks, delta-compressed
  against files already there, xz'd). The first push to a box reuses the files its EB deploy already has
  (~175 MB instead of 556 MB).
- **Rails reloads in place.** A railtie switches staging to the classic autoloader with reloading
  (`cache_classes=false`, `eager_load=false`). A switch touches a stamp, and only the changed files are reloaded.
  Puma and Sidekiq boot lazily (~20 s instead of ~104 s), so a restart only happens when Gemfile or boot config change.
- **Frontend builds on demand, from the code the box is on.** When a page asks for an app's JS, Rails asks a
  long-running webpack watcher on the box to build that entry (about 1–2 s, shared code and node_modules compile
  once) and serves it from `/packs-flash`. Apps nobody opens are never built. On a switch, webpack recompiles only
  the files git changed, and the apps in use are rebuilt before the push returns. The last few apps stay live
  (LRU, `FLASH_BUILDER_APPS`, default 4) and the builder restarts itself fresh above `FLASH_BUILDER_MAX_MB`.
  A page never runs stale JS: if a build is not ready within ~20 s it gets a self-refreshing "building" page,
  build errors are reported in `X-Flash-Build-Errors`, and `flash warm <app>` prebuilds ahead of time.
  The deployed CDN packs are used only right after a normal EB deploy, when they match the code exactly.
- **Migrations are listed, never run** (the staging DB is shared).
- **Flash mode lives outside the repo** (a wrapper `config.ru`, Puma config and systemd drop-ins), so any branch,
  master included, runs in it unchanged.

## Access

There are no open ports. The control API listens on `127.0.0.1:7711` and is reached through an AWS SSM
port-forward, so IAM decides who can connect. Every call also needs:

- **A flash token.** The box stores only its SHA-256 hash, plus a name, an expiry (max 90 days) and scopes:
  `deploy` (sync/use/status/logs/warm), `rails`, and `sh` (root shell, admin only).
- **An AWS identity proof.** The CLI sends a presigned STS `GetCallerIdentity` URL built from your own credentials.
  The box asks STS who signed it, and the answer must match the ARN the token is bound to. A leaked token is
  useless without that identity's live AWS credentials.

Revocation takes effect on the next call. Every call is written to an audit log (`flash logs audit`).

```
flash login                 # people: paste a token, or create your own (bound to your AWS identity)
flash token create bot-ci --arn arn:aws:sts::<acct>:assumed-role/<bot-role>/* --scopes deploy --days 30
flash token list | revoke <name> ; flash whoami ; flash logout
```

Token lookup order: `FLASH_TOKEN`, `FLASH_TOKEN_FILE`, macOS Keychain, then `~/.config/flash/token`. With no token,
people get `flash login` in a terminal; bots get an error with instructions.

## Install on a box (admin)

Needs AWS access to the staging account (`AWS_PROFILE=mit-staging`, us-west-2) and the npm token for the private
`@vectord` packages in SSM at `/scaler/staging/scaler-staging-<n>/flash-npm-token`.

```
FLASH_STAGING=12 bin/flash-admin install   # kit to /opt/flash, admin token bound to your ARN, services set up
FLASH_STAGING=12 bin/flash use master      # first push seeds the box
FLASH_STAGING=12 bin/flash-admin update    # ship kit changes; restarts only the services whose files changed
FLASH_STAGING=12 bin/flash-admin undo      # restore the deployed tree, remove everything flash added
```

## Commands

```
flash sync [label] | use <branch|sha> | status | warm <app>... | rails '<ruby>' | console
      migrate status | preview | up --yes | down <version> --yes
      logs switch|web|sidekiq|webpack|runner|rails|audit [n] | sh '<cmd>' | url
      login | logout | whoami | token create|list|revoke
```

Pick the box with `FLASH_STAGING=<n>` (default 3, the only box running flash).

Migrations are never run by a sync (the slot shares the staging database with others; normal staging deploys skip
them too). `flash migrate preview` prints the SQL of the pending migrations without applying anything; `up`/`down`
apply them to the box's configured database and need `--yes`. Data migrations (`db/data`) are not covered.

## Layout

```
bin/flash, bin/flash-admin    CLI (your machine or agent)
box/control.rb                control API: auth, audit, receives packs
box/switch.sh, frontend.sh    check out a commit, reload or restart, keep frontend deps current
box/flash_builder.js          on-demand webpack builder (webpack.flash.js wraps the branch's own config)
box/flash_railtie.rb, ...     flash mode for Puma, Sidekiq, runner and console
box/setup.sh, undo.sh         one-time install and full rollback
test/check.sh                 offline self-test (RUBY=/usr/bin/ruby test/check.sh), incl. test/rails_hook_test.rb
test/e2e.sh                   live check from the public URL: edit a view + JS, sync, time until both are visible
test/stress.sh                17 kinds of MIT changes (routes, locales, errors, scss, Sprockets, shared JS, webpack
                              config, initializer, Gemfile, jobs, rapid syncs, a reload storm under load) checked from
                              the public URL; prints the box's own live time next to the public-URL time
test/buildall.sh              box-side: build every frontend app through the builder; per-app time, memory, own errors
```

## Status

Proof of concept, running on scaler-staging-3 (Spot c6a.large, 4 GB; a reclaim wipes flash: `flash-admin install`,
then `flash sync` a master checkout). Measured there on 17-18 Dec 2026:

- A Ruby edit (model, locale, error and recovery) is live on the box 1.5-1.7s after `flash sync`; a route edit 3.5-4s
  (routes are redrawn only when a routes file changes). SCSS and shared JS rebuild in 0.3-1.7s, live in 1.4-5s.
- All 94 frontend apps build (test/buildall.sh): median first build 3.7s, p90 26s, builder peak 1.4 GB.
- A crawl of 638 GET pages from the public URL: no flash errors; 200 pages median 0.5s, p90 2s. The remaining 500s are
  app bugs on logged-out pages.
- A reload storm (15 reloads under 4 concurrent clients) and four concurrent crawlers: no 5xx from flash.
- While a crawl hits every app: Ruby edits live in 2-3s, route edits ~5s, frontend rebuilds 1.5-2.5s on the box. A page
  waiting on a build when a reload is queued gets the self-refreshing 503 instead of holding the reload up.

Expect rough edges.
