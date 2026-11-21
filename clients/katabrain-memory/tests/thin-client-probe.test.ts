// KataBrain thin-client probes.
//
// Every KataBrain client, terminal or agent, is a Gbrain thin client: it holds
// OAuth client credentials for the remote brain and no database access.
// Through Gbrain 0.50 three memory verbs bound a local engine before routing
// remote; 0.60 fixed that upstream. These probes run against the pristine
// pinned tree and fail if a release brings the defect back. They run in CI, in
// the agent image build, and in the client's `configure`.
//
// The remote is a closed loopback port, so every routed call fails fast and the
// assertion is where it failed: at the remote, never by asking for a local
// database. Copy this file into the Gbrain checkout's test/ directory to run
// it; it uses only the exported `runCli` helper.
import { describe, test, expect, beforeEach, afterEach } from 'bun:test';
import { mkdtempSync, rmSync, writeFileSync, mkdirSync } from 'fs';
import { join } from 'path';
import { tmpdir } from 'os';
import { runCli, type CliResult } from './helpers/cli-spawn.ts';

let home: string;

beforeEach(() => {
  home = mkdtempSync(join(tmpdir(), 'katabrain-thin-client-'));
  mkdirSync(join(home, '.gbrain'), { recursive: true });
  writeFileSync(join(home, '.gbrain', 'config.json'), JSON.stringify({
    engine: 'postgres',
    remote_mcp: {
      issuer_url: 'http://127.0.0.1:1',
      mcp_url: 'http://127.0.0.1:1/mcp',
      oauth_client_id: 'cid',
      oauth_client_secret: 'csecret',
    },
  }));
});

afterEach(() => {
  try { rmSync(home, { recursive: true, force: true }); } catch { /* best-effort */ }
});

function run(args: string[]): Promise<CliResult> {
  return runCli(args, { home, env: { GBRAIN_REMOTE_CLIENT_SECRET: undefined } });
}

function neverAsksForLocalDatabase(r: CliResult): void {
  expect(r.stderr).not.toContain('No database URL');
  expect(r.stderr).not.toContain('database_url is missing');
  expect(r.stderr).not.toContain('gbrain init');
}

describe('KataBrain thin-client probes', () => {
  test('`capture` routes to the remote brain', async () => {
    const r = await run(['capture', 'KataBrain thin-client probe', '--json']);
    expect(r.exitCode).toBe(1);
    expect(r.stderr).toContain('OAuth discovery');
    neverAsksForLocalDatabase(r);
  });

  test('`recall <entity>` routes to the remote brain', async () => {
    const r = await run(['recall', 'katabrain-thin-client-probe', '--json']);
    expect(r.exitCode).toBe(1);
    expect(r.stderr).toContain('OAuth discovery');
    neverAsksForLocalDatabase(r);
  });

  test('`forget <id>` routes to the remote brain', async () => {
    const r = await run(['forget', '1']);
    expect(r.exitCode).toBe(1);
    expect(r.stderr).toContain('OAuth discovery');
    neverAsksForLocalDatabase(r);
  });

  test('`recall --query` refuses cleanly and names the remote route', async () => {
    const r = await run(['recall', '--query', 'katabrain-thin-client-probe']);
    expect(r.exitCode).toBe(1);
    expect(r.stderr).toContain('requires_local_engine');
    expect(r.stderr).toContain('--budget-policy');
    neverAsksForLocalDatabase(r);
  });
});
