// katabrain brain relay: makes the brain reachable inside the agent container
// as http://localhost:<port>.
//
// Gbrain's OAuth issuer must be https:// or http://localhost (an MCP SDK
// rule), and the brain's issuer is http://localhost:<port>, so the agent's thin
// client has to reach it under that name. Sharing the brain container's network
// namespace would do it, and would also put Postgres within the agent's reach;
// this relay forwards the one port over the Compose network instead.
//
// KATABRAIN_BRAIN_RELAY=<host>:<port>, e.g. gbrain:3131; it listens on
// 127.0.0.1:<port>, or on KATABRAIN_BRAIN_RELAY_LISTEN when set (tests). The
// entrypoint restarts it if it exits.
'use strict';

const net = require('net');

const target = process.env.KATABRAIN_BRAIN_RELAY || '';
const match = /^([a-z0-9][a-z0-9.-]*):([0-9]{1,5})$/.exec(target);
if (!match) {
  console.error(`[brain-relay] KATABRAIN_BRAIN_RELAY must be host:port, got "${target}"`);
  process.exit(64);
}
const host = match[1];
const port = Number(match[2]);
const listen = Number(process.env.KATABRAIN_BRAIN_RELAY_LISTEN || port);

const server = net.createServer((client) => {
  const upstream = net.connect({ host, port });
  const close = () => {
    client.destroy();
    upstream.destroy();
  };
  client.on('error', close);
  upstream.on('error', close);
  client.on('close', close);
  upstream.on('close', close);
  client.pipe(upstream);
  upstream.pipe(client);
});

server.on('error', (error) => {
  console.error(`[brain-relay] ${error.message}`);
  process.exit(1);
});

server.listen(listen, '127.0.0.1', () => {
  console.log(`[brain-relay] localhost:${listen} -> ${host}:${port}`);
});
