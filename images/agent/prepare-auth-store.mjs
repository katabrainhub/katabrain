// katabrain-agent-prepare: creates the main agent's credential store with
// OpenClaw's own code, before AlphaClaw onboards.
//
// Why: AlphaClaw 0.9.37 saves the model key into the agent's SQLite store when
// that store exists, and into the legacy auth-profiles.json when it does not.
// On a fresh volume it never exists yet, and OpenClaw 2026.10.2 then refuses
// `openclaw onboard` (AUTH_PROFILE_MIGRATION_REQUIRED), so fresh onboarding
// fails, through the web wizard as through kb. Opening the database through
// OpenClaw creates it with OpenClaw's schema and registration; AlphaClaw then
// writes into it and the legacy file never appears.
//
// Run with the gateway's environment (OPENCLAW_STATE_DIR and friends). Exits
// 0 when the store exists afterwards, printing its path.
import { readdirSync, existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const dist = process.env.KATABRAIN_OPENCLAW_DIST || '/app/node_modules/openclaw/dist';
const facade = readdirSync(dist).find((name) => /^openclaw-agent-db-[A-Za-z0-9_-]+\.mjs$/.test(name)
  && /export \{[^}]*\bopenOpenClawAgentDatabase\b[^}]*\bresolveOpenClawAgentSqlitePath\b/.test(
    readFileSyncSafe(join(dist, name))));
if (!facade) {
  console.error('[agent-prepare] cannot find OpenClaw\'s agent database module; this OpenClaw is not the one pinned');
  process.exit(64);
}

const db = await import(pathToFileURL(join(dist, facade)).href);
const options = { agentId: 'main', env: process.env };
const path = db.resolveOpenClawAgentSqlitePath(options);
if (!existsSync(path)) {
  db.openOpenClawAgentDatabase(options);
  await db.closeOpenClawAgentDatabasesAsync();
}
if (!existsSync(path)) {
  console.error(`[agent-prepare] OpenClaw did not create ${path}`);
  process.exit(1);
}
console.log(path);
process.exit(0);

function readFileSyncSafe(file) {
  try {
    return readFileSync(file, 'utf8');
  } catch {
    return '';
  }
}
