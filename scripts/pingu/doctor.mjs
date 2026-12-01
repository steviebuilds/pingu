import { dataChecks, defaultClaudeDirs, healthCheck, installChecks, lingerCheck, loginChecks, printResults, readJson, serviceManagerCheck, toolChecks } from './checks.mjs';
import { loadConfig, parseArgs, unitNames } from './lib.mjs';

export const DOCTOR_HELP = `usage: pingu doctor [--data-dir DIR] [--no-service] [--json]

Checks the tools, Claude logins, config, git and (unless --no-service) the installed server unit, timers and /api/health.
Prints one line per check with a fix for each problem. Exits 1 if any check fails; warnings do not fail it.

  --no-service   skip the unit, timers, linger and health checks (for CI and for a data dir you have not installed yet)
  --json         print the results as JSON`;

export async function doctor(argv, { dataDir, env = process.env }) {
  const { flags } = parseArgs(argv, { booleans: ['no-service', 'json', 'help'], values: ['data-dir'] });
  if (flags.help) {
    console.log(DOCTOR_HELP);
    return 0;
  }
  const { file, config } = loadConfig(dataDir, env);
  const results = [...toolChecks(env)];
  const accounts = readJson(`${dataDir}/accounts.json`).value;
  const pool = Array.isArray(accounts?.pool) ? accounts.pool.filter((entry) => entry?.configDir && entry.enabled !== false).map((entry) => entry.configDir) : [];
  results.push(...loginChecks(pool.length ? pool : defaultClaudeDirs(env), env));
  results.push(...dataChecks(dataDir, file, config, env));
  if (!flags['no-service']) {
    results.push(serviceManagerCheck(env, { required: true }));
    const linger = lingerCheck(env);
    if (linger) results.push(linger);
    results.push(...installChecks(dataDir, config, env));
    results.push(await healthCheck(config));
  }
  if (flags.json) {
    console.log(JSON.stringify({ dataDir, configFile: file, units: unitNames(dataDir, config, env), results }, null, 2));
    return results.some((r) => r.level === 'fail') ? 1 : 0;
  }
  console.log(`Pingu doctor for ${dataDir}`);
  const { failed, warned } = printResults(results);
  console.log(failed ? `\n${failed} problem${failed === 1 ? '' : 's'} to fix${warned ? `, ${warned} warning${warned === 1 ? '' : 's'}` : ''}.` : `\nAll checks passed${warned ? ` (${warned} warning${warned === 1 ? '' : 's'})` : ''}.`);
  return failed ? 1 : 0;
}
