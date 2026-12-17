// flash-webpack.service: one long-lived webpack watcher that builds frontend entries on demand.
// Rails asks over a unix socket: "ensure frontend/mba frontend/base" -> builds what's missing, answers when ready.
// Webpack's watcher recompiles only files git changed on a switch; shared code and node_modules compile once.
// Protocol (one line each): ensure <names...> | settle | status   ->   one line back.
const fs = require('fs');
const net = require('net');
const path = require('path');
const { spawnSync } = require('child_process');

const APP = process.env.FLASH_APP || '/var/app/current';
const RUN = process.env.FLASH_RUN || '/opt/flash/run';
const SOCK = path.join(RUN, 'builder.sock');
const STATE = path.join(RUN, 'wanted.json');
const DEPS = process.env.FLASH_DEPS || '/opt/flash/deps.sh';
const KEEP = Number(process.env.FLASH_BUILDER_APPS || 4); // apps (all their entries) kept live besides base/styles (LRU)
const MAX_MB = Number(process.env.FLASH_BUILDER_MAX_MB || 1400); // exit (systemd restarts) above this RSS
const ALWAYS = ['frontend/base', 'frontend/styles']; // on every frontend page

const log = (...a) => console.log(new Date().toISOString(), ...a);
// One page pulls many entries of a few apps (frontend/scaler_landing/*, frontend/tracking/*): evict per app, not per entry.
const appOf = (n) => n.split('/').slice(0, 2).join('/');
// Apps a page asked for within PIN_MS stay even past KEEP: each build rewrites the manifest with only the kept
// entries, so evicting an app a page is still rendering made that page a 500 (seen with 4 concurrent crawlers).
const PIN_MS = 60000;
const askedAt = new Map();
function keepRecent(list, now = Date.now()) {
  const apps = [];
  return list.filter((n) => {
    const a = appOf(n);
    if (apps.includes(a)) return true;
    if (apps.length >= KEEP && !(now - (askedAt.get(a) || 0) < PIN_MS)) return false;
    apps.push(a);
    return true;
  });
}
if (process.argv[2] === '--selftest') {
  const assert = require('assert');
  const page = ['frontend/sl/common', 'frontend/sl/index', 'frontend/sl/otp', 'frontend/tracking/a', 'frontend/tracking/b', 'frontend/x/y'];
  assert.deepStrictEqual(keepRecent(page), page, 'a 7-entry page of 3 apps stays whole');
  assert.deepStrictEqual(keepRecent(['frontend/e/1', 'frontend/d/1', 'frontend/c/1', 'frontend/b/1', 'frontend/a/1', 'frontend/e/2']),
    ['frontend/e/1', 'frontend/d/1', 'frontend/c/1', 'frontend/b/1', 'frontend/e/2'], 'fifth app evicted, kept app gains entries');
  const grp = (name, initial, parents = []) => ({ name, isInitial: () => initial, parentsIterable: parents });
  const a = grp('frontend/a/index', true); const b = grp('frontend/b/index', true);
  const lazy = grp(null, false, [a, b]);
  const mod = (...groups) => ({ module: { chunksIterable: [{ groupsIterable: groups }] } });
  assert.deepStrictEqual(errorOwners(mod(lazy)).sort(), ['frontend/a/index', 'frontend/b/index'], 'async chunk errors belong to every parent entry');
  assert.deepStrictEqual(errorOwners(mod(a)), ['frontend/a/index']);
  assert.strictEqual(errorOwners({}), null, 'module-less errors count for every page');
  askedAt.set('frontend/a', 1000);
  assert.deepStrictEqual(keepRecent(['frontend/e/1', 'frontend/d/1', 'frontend/c/1', 'frontend/b/1', 'frontend/a/1'], 2000),
    ['frontend/e/1', 'frontend/d/1', 'frontend/c/1', 'frontend/b/1', 'frontend/a/1'], 'app asked for a second ago stays past KEEP');
  assert.strictEqual(keepRecent(['frontend/e/1', 'frontend/d/1', 'frontend/c/1', 'frontend/b/1', 'frontend/a/1'], 1000 + PIN_MS).length, 4, 'then it can go');
  askedAt.clear();
  console.log('builder selftest ok');
  process.exit(0);
}
let recent = [];
try { recent = keepRecent(JSON.parse(fs.readFileSync(STATE, 'utf8')).filter((n) => typeof n === 'string')); } catch (e) { /* first run */ }
// A restart (memory cap, switch) cold-builds everything wanted before answering: bring back only the latest app.
recent = recent.filter((n) => appOf(n) === appOf(recent[0]));
const wanted = new Set([...ALWAYS, ...recent]);

let building = true;
let started = Date.now();
let last = { at: 0, startedAt: 0, ms: 0, errors: [], owners: [], entries: [] };
let waiters = [];
let changedAt = 0; // last source file change the watcher saw
// Entries dropped from the build stop being watched, so webpack's module cache can't see edits made meanwhile.
const dropped = new Set();
let purge = false;

// Entrypoints whose build includes the failing module (walking up from async chunks); null = counts for every page.
function errorOwners(err) {
  const m = err.module;
  if (!m || !m.chunksIterable) return null;
  const names = new Set();
  const seen = new Set();
  const walk = (g) => {
    if (seen.has(g)) return;
    seen.add(g);
    if (g.isInitial() && g.name) names.add(g.name);
    for (const p of g.parentsIterable) walk(p);
  };
  for (const c of m.chunksIterable) for (const g of c.groupsIterable) walk(g);
  return names.size ? [...names] : null;
}
// Errors that affect any of these entries: a page shouldn't report another app's broken build.
const errorsFor = (names) => last.errors.filter((e, i) => !names.length || !last.owners[i] || last.owners[i].some((o) => names.includes(o)));

function flush() {
  const still = [];
  waiters.forEach((w) => (w.ready() ? w.done() : still.push(w)));
  waiters = still;
}

// App dir for an entry, so its own node_modules get installed before its first build.
function appDir(name) {
  const m = name.match(/^frontend\/([^/]+)/);
  const dir = m && path.join(APP, 'frontend/src/apps', m[1]);
  return dir && fs.existsSync(path.join(dir, 'package.json')) ? dir : null;
}

// Once per app per process: lockfiles only change on a switch, and frontend.sh restarts us when deps change.
const depsDone = new Set();
function installDeps(names) {
  names.forEach((n) => {
    const dir = appDir(n);
    if (!dir || depsDone.has(dir)) return;
    depsDone.add(dir);
    const r = spawnSync('bash', [DEPS, path.relative(APP, dir)], { stdio: ['ignore', 'pipe', 'inherit'] });
    if (r.status !== 0) log(`deps failed for ${dir}: ${r.error ? r.error.message : `exit ${r.status}`}`);
    // New node_modules: the file cache may still hold "not found" from an earlier resolve.
    if (String(r.stdout).includes('changed')) purge = true;
  });
}
installDeps([...wanted]);

const webpack = require(path.join(APP, 'node_modules/webpack'));
const { config, knownEntries } = require('./webpack.flash.js')(wanted, (compiler) => {
  compiler.hooks.invalid.tap('flash', (file) => { building = true; if (file) changedAt = Date.now(); });
  compiler.hooks.watchRun.tap('flash', () => {
    building = true; started = Date.now();
    if (!purge) return;
    // invalidate() reports no changed files, so webpack would reuse its cached reads of the unwatched files.
    compiler.inputFileSystem.purge();
    purge = false;
    log('file cache cleared: a dropped entry came back');
  });
  compiler.hooks.done.tap('flash', (stats) => {
    const j = stats.toJson({ all: false, errors: true, entrypoints: true });
    last = {
      at: Date.now(), startedAt: started, ms: Date.now() - started,
      errors: j.errors.map((e) => String(e).split('\n').slice(0, 8).join('\n')),
      owners: stats.compilation.errors.length === j.errors.length ? stats.compilation.errors.map(errorOwners) : j.errors.map(() => null),
      entries: Object.keys(j.entrypoints || {}),
    };
    log(`built ${last.entries.length} entries in ${last.ms}ms, ${last.errors.length} errors`);
    // An app can import another app's files (code_editor -> rich_text_editor): install that app's deps too, rebuild.
    const imported = [...new Set(last.errors.filter((e) => e.includes("Can't resolve"))
      .map((e) => (e.match(/^\.\/frontend\/src\/apps\/([^/]+)\//) || [])[1]).filter(Boolean))]
      .map((a) => `frontend/${a}`).filter((n) => appDir(n) && !depsDone.has(appDir(n)));
    if (imported.length) {
      log(`installing deps of imported apps: ${imported.join(' ')}`);
      installDeps(imported);
      purge = true; // the file cache still holds the failed lookups
      watching.invalidate();
      return;
    }
    building = false;
    flush();
    // Webpack's cache only grows; restart fresh (systemd) once idle with nobody waiting. wanted.json survives.
    const rss = process.memoryUsage().rss / 1048576;
    if (rss > MAX_MB && !waiters.length) { log(`rss ${Math.round(rss)}MB > ${MAX_MB}MB, restarting fresh`); process.exit(0); }
  });
});

const watching = webpack(config).watch(config.watchOptions, (err) => { if (err) { log('webpack fatal', err); process.exit(1); } });

// Make these entries part of the build (LRU by app); true if something had to be added.
function want(names) {
  const add = names.filter((n) => !wanted.has(n));
  if (add.some((n) => dropped.has(n))) purge = true;
  add.forEach((n) => dropped.delete(n));
  installDeps(names);
  const apps = names.filter((n) => !ALWAYS.includes(n));
  apps.forEach((n) => askedAt.set(appOf(n), Date.now()));
  if (apps.length) {
    recent = keepRecent([...apps, ...recent.filter((n) => !apps.includes(n))]);
    const before = [...wanted];
    wanted.clear();
    [...ALWAYS, ...recent].forEach((n) => wanted.add(n));
    before.filter((n) => !wanted.has(n)).forEach((n) => dropped.add(n));
    fs.writeFile(STATE, JSON.stringify(recent), () => {});
  }
  if (add.length) { building = true; watching.invalidate(); }
  return add.length > 0;
}

function ensure(names, reply) {
  const firstBuildDone = last.at > 0;
  const known = knownEntries();
  const unknown = firstBuildDone ? names.filter((n) => !known[n]) : [];
  if (unknown.length) return reply(`unknown ${unknown.join(' ')}`);

  const askedAt = Date.now();
  // Ready once a finished build started after this ask's add and after every file change made before the ask.
  // Not "once idle": other pages' builds would starve this one while several apps are in use.
  const w = { after: Math.max(want(names) ? askedAt : 0, changedAt) };
  w.ready = () => {
    if (!(last.at > 0) || last.startedAt < w.after) return false;
    if (names.every((n) => last.entries.includes(n))) return true;
    if (names.some((n) => !wanted.has(n))) {
      // Other pages pushed this app out of the LRU before it was built: put it back and wait for that build.
      want(names);
      w.after = Date.now();
      return false;
    }
    // Wanted but not in the last build (another page just re-added it): wait for the build already coming. Idle and
    // still missing means the entry itself is broken: answer, so the page shows the error.
    return !building;
  };
  w.done = () => reply(`ok ${last.ms} ${errorsFor(names).length}`);
  if (w.ready()) w.done(); else waiters.push(w);
}

function settle(reply) {
  // Give the watcher time to notice files a switch just rewrote (aggregateTimeout 200ms), then wait for idle.
  setTimeout(() => {
    const w = { ready: () => !building && last.at > 0, done: () => reply(`ok ${last.errors.length} ${(last.errors[0] || '').replace(/\n/g, ' | ').slice(0, 400)}`) };
    if (w.ready()) w.done(); else waiters.push(w);
  }, 600);
}

try { fs.unlinkSync(SOCK); } catch (e) { /* not there */ }
net.createServer((sock) => {
  let buf = '';
  const reply = (line) => { try { sock.end(`${line}\n`); } catch (e) { /* client gave up */ } };
  sock.on('error', () => {});
  sock.on('data', (d) => {
    buf += d;
    if (!buf.includes('\n')) return;
    const [cmd, ...args] = buf.trim().split(/\s+/);
    if (cmd === 'ensure') ensure(args.filter((n) => /^(frontend|javascript)\/[\w./-]+$/.test(n)), reply);
    else if (cmd === 'settle') settle(reply);
    else if (cmd === 'entries') reply(Object.keys(knownEntries()).sort().join(' '));
    else if (cmd === 'status') reply(JSON.stringify({ building, wanted: [...wanted], last, rssMB: Math.round(process.memoryUsage().rss / 1048576) }));
    else reply('error unknown command');
  });
}).listen(SOCK, () => { fs.chmodSync(SOCK, 0o660); log(`listening on ${SOCK}, wanted: ${[...wanted].join(' ')}`); });

['SIGTERM', 'SIGINT'].forEach((s) => process.on(s, () => { try { fs.unlinkSync(SOCK); } catch (e) { /* gone */ } process.exit(0); }));
