// Pingu server entry point: node --disable-warning=ExperimentalWarning server/index.mjs
import { createPingu } from './app.mjs';
import { VERSION, checkConfig, loadConfig, runCaps } from './config.mjs';
import { acquireServerLock } from './lock.mjs';

const config = loadConfig();
try {
  checkConfig(config);
} catch (error) {
  console.error(`pingu: ${error.message}`);
  process.exit(1);
}
let releaseLock;
try {
  releaseLock = acquireServerLock(config.dbFile);
} catch (error) {
  console.error(`pingu: ${error.message}`);
  process.exit(1);
}
process.on('exit', () => releaseLock());
const pingu = createPingu(config);
pingu.runner.recover();
const port = await pingu.listen();
console.log(`pingu: server ${VERSION} on http://${config.host}:${port} (max ${runCaps(config).maxRuns} runs, ${runCaps(config).maxRunsPerBot} per bot, ${config.allowedLogins.length} allowed login(s))`);
if (config.sharePort) {
  try {
    const sharePort = await pingu.listenShare();
    const sharing = pingu.shares.status();
    console.log(`pingu: share links on http://127.0.0.1:${sharePort}${sharing.on ? '' : ` (link creation off: ${sharing.error})`}`);
  } catch (error) {
    console.error(`pingu: share listener failed to start on 127.0.0.1:${config.sharePort}: ${error.code ?? error.message}`);
  }
}

process.on('SIGHUP', () => pingu.runner.kick());

let stopping = false;
for (const signal of ['SIGTERM', 'SIGINT']) {
  process.on(signal, () => {
    if (stopping) return;
    stopping = true;
    console.log(`pingu: ${signal}, shutting down`);
    // Runs in flight are killed; on the next start they're marked interrupted.
    pingu.runner.shutdown();
    pingu.voice.close();
    try {
      pingu.store.close();
    } catch {}
    process.exit(0);
  });
}
