// Flash build config: wraps the branch's own config/webpack/index.js (works for any branch) and builds only the
// entries pages have asked for (`wanted`), into public/packs-flash. Rails reads that manifest; the CDN is not used
// for frontend packs on a flash box, so pages always run the code the box is on.
const fs = require('fs');
const path = require('path');

const APP = process.env.FLASH_APP || '/var/app/current';
const RUN = process.env.FLASH_RUN || '/opt/flash/run';
process.chdir(APP);

// Every app real (no dev stubs): a preset enabling all apps this branch has, plus legacy app/javascript packs.
function allAppsPreset() {
  const prod = JSON.parse(fs.readFileSync(path.join(APP, 'frontend/config/scaler.production.json'), 'utf8'));
  const all = {};
  ['react', 'vanilla'].forEach((t) => { all[t] = {}; Object.keys(prod[t] || {}).forEach((a) => { all[t][a] = true; }); });
  fs.writeFileSync(path.join(RUN, 'all.development.json'), JSON.stringify(all));
  // Presets resolve from <app>/frontend/config/presets/: climb to / and back down to RUN.
  const up = path.relative(path.join(APP, 'frontend/config/presets'), '/');
  return path.join(up, RUN, 'all').replace(/^\//, '');
}
process.argv.push('--preset', allAppsPreset(), '--enable_legacy_packs');

const common = require(`${APP}/config/webpack/utils/common.js`);
common.settings.public_output_path = 'packs-flash'; // before utils/index.js computes output paths
const appConfig = require(`${APP}/config/webpack/index.js`);

// Same naming as webpack-async-chunk-names-plugin, but an unresolved import() (typo, missing package) no longer
// crashes the whole builder: webpack reports it as a normal build error instead.
function isAsyncBlock(o) {
  for (let p = Object.getPrototypeOf(o); p; p = Object.getPrototypeOf(p)) if (p.constructor.name === 'AsyncDependenciesBlock') return true;
  return false;
}
const SafeAsyncChunkNames = {
  apply: (compiler) => compiler.hooks.compilation.tap('FlashAsyncChunkNames', (compilation) => {
    compilation.hooks.seal.tap('FlashAsyncChunkNames', () => compilation.modules.forEach((m) => (m.blocks || []).forEach((block) => {
      if (!isAsyncBlock(block)) return;
      block.dependencies.forEach((dep) => {
        if (!dep.module || !dep.module.resource) return;
        const { name } = path.parse(dep.module.resource);
        dep.block.chunkName = name;
        dep.block.name = name;
      });
    })));
  }),
};

function onDemand(config, wanted, hooks) {
  const origEntry = config.entry;
  let known = {};
  // Called by webpack on every (re)build, so changing `wanted` + invalidate() adds or drops entries live.
  config.entry = () => {
    const all = typeof origEntry === 'function' ? origEntry() : origEntry;
    known = all;
    const pick = {};
    wanted.forEach((name) => { if (all[name] && !String(all[name]).includes('fallback_entries')) pick[name] = all[name]; });
    return pick;
  };
  // Quick debounce; node_modules only changes on installs (the builder restarts then) and would exhaust inotify.
  config.watchOptions = { aggregateTimeout: 200, ignored: /node_modules/ };
  // The CLI used to pass --mode; without it webpack defaults to production (minifies, emits nothing on any error).
  // Development emits even with errors, like local dev: the broken module throws in the browser, others keep working.
  config.mode = 'development';
  // Own runtime name so it never shares a module registry with anything else on the page.
  config.output = { ...config.output, jsonpFunction: 'webpackJsonpFlash' };
  // Keep HMR + React Refresh (babel injects refresh calls in dev); drop the progress bar and the local-dev metrics
  // reporter (pushes machine info to an internal Prometheus).
  delete config.devServer;
  config.plugins = (config.plugins || []).filter((p) => !['WebpackWatcherPlugin', 'WebpackBarPlugin'].includes(p.constructor.name))
    .map((p) => (p.constructor.name === 'AsyncChunkNames' ? SafeAsyncChunkNames : p));
  config.plugins.push({ apply: (compiler) => hooks(compiler) });
  return { config, knownEntries: () => known };
}

// Returns the main config only: the worker config (if a branch has workers) would wipe public/workers on start.
// shortcut: web workers keep coming from the deploy; build them here if an app starts using one.
module.exports = (wanted, hooks) => {
  const out = appConfig({}, { mode: 'development' });
  return onDemand(Array.isArray(out) ? out[0] : out, wanted, hooks);
};
