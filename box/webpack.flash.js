// Staging live build: only the changed apps, written to public/packs-flash, merged over the CDN manifest by Rails.
// Wraps the branch's own config/webpack/index.js so it works for any branch, main included.
const APP = process.env.FLASH_APP || '/var/app/current';
process.chdir(APP);
const common = require(`${APP}/config/webpack/utils/common.js`);
common.settings.public_output_path = 'packs-flash'; // must happen before utils/index.js computes output paths

const appConfig = require(`${APP}/config/webpack/index.js`);

function liveOnly(config) {
  const origEntry = config.entry;
  config.entry = () => {
    const all = typeof origEntry === 'function' ? origEntry() : origEntry;
    // Dev mode adds stub entries for disabled apps, shared style entries and dev-server entries; the CDN has the real ones.
    const keep = {};
    Object.entries(all).forEach(([name, file]) => {
      const isStub = String(file).includes('fallback_entries');
      const isShared = name === 'frontend/base' || name === 'frontend/styles' || name === 'frontend/error_overlay'
        || name.startsWith('frontend/modules/');
      // Only app entries: dev-server/HMR entries would try to reach a dev server that doesn't exist here.
      if (name.startsWith('frontend/') && !isStub && !isShared) keep[name] = file;
    });
    return keep;
  };
  // Quick debounce; node_modules never changes between installs and would blow the inotify watch limit.
  config.watchOptions = { aggregateTimeout: 300, ignored: /node_modules/ };
  // Own runtime name so it never shares a module registry with CDN bundles on the same page.
  config.output = { ...config.output, jsonpFunction: 'webpackJsonpFlash' };
  // Drop the local-dev metrics reporter (pushes machine info to an internal Prometheus).
  config.plugins = (config.plugins || []).filter((p) => p.constructor.name !== 'WebpackWatcherPlugin');
  // Completion signal for frontend.sh: one line per finished build (epoch ms, error count, first error).
  config.plugins.push({
    apply: (compiler) => {
      // Rebuild started (a watched file changed): lets frontend.sh tell "building" from "not affected".
      compiler.hooks.invalid.tap('FlashInvalid', () => require('fs').writeFileSync('/opt/flash/run/webpack.invalid', `${Date.now()}\n`));
      compiler.hooks.done.tap('FlashDone', (stats) => {
      const { errors } = stats.toJson({ all: false, errors: true });
      const first = errors.length ? String(errors[0]).split('\n').slice(0, 3).join(' | ') : '';
      require('fs').writeFileSync('/opt/flash/run/webpack.done', `${Date.now()} ${errors.length} ${first}\n`);
      });
    },
  });
  return config;
}

module.exports = (env, argv) => {
  const out = appConfig(env, argv);
  return Array.isArray(out) ? [liveOnly(out[0]), ...out.slice(1)] : liveOnly(out);
};
