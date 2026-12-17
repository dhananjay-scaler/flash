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
const KEEP = Number(process.env.FLASH_BUILDER_APPS || 4); // entries kept live besides base/styles (LRU)
const MAX_MB = Number(process.env.FLASH_BUILDER_MAX_MB || 1400); // exit (systemd restarts) above this RSS
const ALWAYS = ['frontend/base', 'frontend/styles']; // on every frontend page

const log = (...a) => console.log(new Date().toISOString(), ...a);
let recent = [];
try { recent = JSON.parse(fs.readFileSync(STATE, 'utf8')).filter((n) => typeof n === 'string').slice(0, KEEP); } catch (e) { /* first run */ }
const wanted = new Set([...ALWAYS, ...recent]);

let building = true;
let started = Date.now();
let last = { at: 0, startedAt: 0, ms: 0, errors: [], entries: [] };
let waiters = [];

function flush() {
  const still = [];
  waiters.forEach((w) => (w.ready() ? w.done() : still.push(w)));
  waiters = still;
}

const webpack = require(path.join(APP, 'node_modules/webpack'));
const { config, knownEntries } = require('./webpack.flash.js')(wanted, (compiler) => {
  compiler.hooks.invalid.tap('flash', () => { building = true; });
  compiler.hooks.watchRun.tap('flash', () => { building = true; started = Date.now(); });
  compiler.hooks.done.tap('flash', (stats) => {
    const j = stats.toJson({ all: false, errors: true, entrypoints: true });
    last = {
      at: Date.now(), startedAt: started, ms: Date.now() - started,
      errors: j.errors.map((e) => String(e).split('\n').slice(0, 8).join('\n')),
      entries: Object.keys(j.entrypoints || {}),
    };
    building = false;
    log(`built ${last.entries.length} entries in ${last.ms}ms, ${last.errors.length} errors`);
    flush();
    // Webpack's cache only grows; restart fresh (systemd) once idle with nobody waiting. wanted.json survives.
    const rss = process.memoryUsage().rss / 1048576;
    if (rss > MAX_MB && !waiters.length) { log(`rss ${Math.round(rss)}MB > ${MAX_MB}MB, restarting fresh`); process.exit(0); }
  });
});

const watching = webpack(config).watch(config.watchOptions, (err) => { if (err) { log('webpack fatal', err); process.exit(1); } });

// App dir for an entry, so its own node_modules get installed before its first build.
function appDir(name) {
  const m = name.match(/^frontend\/([^/]+)/);
  const dir = m && path.join(APP, 'frontend/src/apps', m[1]);
  return dir && fs.existsSync(path.join(dir, 'package.json')) ? dir : null;
}

function ensure(names, reply) {
  const askedAt = Date.now();
  const firstBuildDone = last.at > 0;
  const known = knownEntries();
  const unknown = firstBuildDone ? names.filter((n) => !known[n]) : [];
  if (unknown.length) return reply(`unknown ${unknown.join(' ')}`);

  const add = names.filter((n) => !wanted.has(n));
  add.forEach((n) => {
    const dir = appDir(n);
    if (dir) {
      const r = spawnSync(DEPS, [path.relative(APP, dir)], { stdio: 'inherit' });
      if (r.status !== 0) log(`deps failed for ${dir}`);
    }
  });
  const apps = names.filter((n) => !ALWAYS.includes(n));
  if (apps.length) {
    recent = [...apps, ...recent.filter((n) => !apps.includes(n))].slice(0, KEEP);
    wanted.clear();
    [...ALWAYS, ...recent].forEach((n) => wanted.add(n));
    fs.writeFile(STATE, JSON.stringify(recent), () => {});
  }
  if (add.length) { building = true; watching.invalidate(); }

  const w = {
    // Ready once a build that started after an add has finished (or, if nothing was added, once idle).
    ready: () => !building && last.at > 0 && (!add.length || last.startedAt >= askedAt),
    done: () => reply(`ok ${last.ms} ${last.errors.length}`),
  };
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
    else if (cmd === 'status') reply(JSON.stringify({ building, wanted: [...wanted], last, rssMB: Math.round(process.memoryUsage().rss / 1048576) }));
    else reply('error unknown command');
  });
}).listen(SOCK, () => { fs.chmodSync(SOCK, 0o660); log(`listening on ${SOCK}, wanted: ${[...wanted].join(' ')}`); });

['SIGTERM', 'SIGINT'].forEach((s) => process.on(s, () => { try { fs.unlinkSync(SOCK); } catch (e) { /* gone */ } process.exit(0); }));
