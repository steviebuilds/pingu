import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { doctor } from './doctor.mjs';
import { init } from './init.mjs';
import { ENGINE, UsageError, loadConfig, parseArgs, resolveDataDir, run, unitNames } from './lib.mjs';
import { SearchError, search } from './search.mjs';

const HELP = `pingu: set up, check and search your Pingu install

usage: pingu <command> [options]

commands
  init      create your data dir from the example, write pingu.env, install the server and timers
  doctor    check the tools, config, service and health; print the fix for each problem
  search    search your notes: pingu search "<query>" [--limit N] [--path-glob G] [--rebuild] [--json]
  paths     show the engine checkout, the data dir (and why it was chosen), the config file and the unit names
  version   show the engine version and the server version
  help      show this text; "pingu <command> --help" shows a command's options

The data dir is --data-dir, else $PINGU_DATA_DIR, else $PINGU_CREW_DIR (old name), else ~/.pingu.`;

function engineVersion() {
  const described = run('git', ['-C', ENGINE, 'describe', '--tags', '--always', '--dirty'], { timeout: 5000 });
  return described.status === 0 && described.stdout.trim() ? described.stdout.trim() : 'unknown (not a git checkout)';
}

function serverVersion() {
  try {
    return JSON.parse(readFileSync(join(ENGINE, 'server', 'package.json'), 'utf8')).version ?? 'unknown';
  } catch {
    return 'unknown';
  }
}

function showVersion(argv) {
  const { flags } = parseArgs(argv, { booleans: ['json'] });
  const info = { engine: engineVersion(), server: serverVersion() };
  if (flags.json) console.log(JSON.stringify(info));
  else console.log(`pingu ${info.engine}\nserver ${info.server}`);
  return 0;
}

function showPaths(argv, dataDir, env) {
  const { flags } = parseArgs(argv, { booleans: ['json'], values: ['data-dir'] });
  const { file, config } = loadConfig(dataDir, env);
  const units = unitNames(dataDir, config, env);
  const source = flags['data-dir'] ? '--data-dir' : env.PINGU_DATA_SOURCE || 'unknown';
  const info = {
    engine: ENGINE,
    dataDir,
    dataSource: source,
    configFile: file,
    configFileExists: existsSync(file),
    unitManager: units.kind,
    serverUnit: units.server,
    timerUnits: units.timers,
  };
  if (flags.json) {
    console.log(JSON.stringify(info, null, 2));
    return 0;
  }
  console.log(`engine       ${info.engine}`);
  console.log(`data dir     ${info.dataDir}  (${info.dataSource})`);
  console.log(`config file  ${info.configFile}${info.configFileExists ? '' : '  (not there yet: run pingu init)'}`);
  console.log(`${units.kind === 'launchd' ? 'launchd' : 'systemd'} units`);
  console.log(`  server     ${units.server}`);
  console.log(`  routines   ${units.timers.length ? units.timers.join(' ') : '(none: schedules.json is missing or empty)'}`);
  return 0;
}

async function runSearch(argv, dataDir) {
  const { flags, positional } = parseArgs(argv, { booleans: ['rebuild', 'json', 'help'], values: ['limit', 'path-glob', 'data-dir'] });
  if (flags.help) {
    console.log('usage: pingu search "<query>" [--limit N] [--path-glob G] [--rebuild] [--json]\n\nSearches the *.md and *.txt files in your data dir with a local full-text index (state/search/index.db, safe to delete).\nSeveral words must all match; if nothing does, any word may match. "quoted phrases" and prefix* work.\n  --limit N      number of files to show (default 10)\n  --path-glob G  only paths matching the glob, e.g. "roles/*" or "memory/**"\n  --rebuild      throw the index away and build it again');
    return 0;
  }
  const query = positional.join(' ').trim();
  if (!query) throw new UsageError('give a query: pingu search "northwind invoice"');
  const limit = flags.limit === undefined ? 10 : Number(flags.limit);
  if (!Number.isInteger(limit) || limit < 1) throw new UsageError('--limit must be a whole number of 1 or more');
  if (!existsSync(dataDir)) throw new UsageError(`data dir ${dataDir} does not exist (run pingu init, or pass --data-dir)`);
  const outcome = await search(dataDir, query, { limit, pathGlob: flags['path-glob'], rebuild: Boolean(flags.rebuild) });
  if (flags.json) {
    console.log(JSON.stringify(outcome.results, null, 2));
    return outcome.results.length ? 0 : 1;
  }
  if (outcome.results.length === 0) {
    console.log(`No matches for "${query}" in ${outcome.files} files.`);
    return 1;
  }
  for (const hit of outcome.results) {
    console.log(`${hit.path}:${hit.line}`);
    console.log(`  ${hit.snippet}`);
  }
  return 0;
}

async function main(argv) {
  const [command, ...rest] = argv;
  const env = process.env;
  if (!command || command === 'help' || command === '--help' || command === '-h') {
    console.log(HELP);
    return 0;
  }
  if (command === 'version' || command === '--version' || command === '-v') return showVersion(rest);
  const flagged = parseArgs(rest, { booleans: ['yes', 'no-install', 'dry-run', 'force-merge', 'no-service', 'json', 'rebuild', 'help'], values: ['data-dir', 'limit', 'path-glob'] }).flags;
  const dataDir = resolveDataDir(flagged['data-dir'], env);
  const context = { dataDir, env };
  switch (command) {
    case 'paths':
      return showPaths(rest, dataDir, env);
    case 'init':
      return init(rest, context);
    case 'doctor':
      return doctor(rest, context);
    case 'search':
      return runSearch(rest, dataDir);
    default:
      throw new UsageError(`unknown command "${command}". Run: pingu help`);
  }
}

main(process.argv.slice(2)).then(
  (code) => {
    process.exitCode = code;
  },
  (error) => {
    if (error instanceof UsageError) {
      console.error(`pingu: ${error.message}`);
      process.exitCode = 2;
    } else if (error instanceof SearchError) {
      console.error(`pingu: ${error.message}`);
      process.exitCode = 1;
    } else {
      console.error(`pingu: ${error?.stack || error}`);
      process.exitCode = 1;
    }
  },
);
