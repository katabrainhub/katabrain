# Add KataBrain to an existing OpenClaw or AlphaClaw

You already run OpenClaw (or AlphaClaw) in Docker and want it to remember into
a KataBrain brain: capture what you tell it, answer from what you saved, the
same brain your terminals use. This guide adds the brain beside it, without
touching the rest of your setup.

What your agent gets:

- Gbrain's **thin client**, at the brain's exact release, as one binary in
  `/opt/katabrain`. It holds an OAuth client credential of its own, never a
  database credential.
- The **memory contract** and the **capture** and **query** skills, which tell
  the agent that the brain is the user's memory and how to use it, and the
  **governing-file rules**: the agent proposes changes to its own instructions
  and allowlist, and never writes them itself.
- One **exec allowlist** entry, `/opt/katabrain/bin/gbrain`, so it never has
  to ask to use the brain.

## Before you start

- Docker on the machine your OpenClaw runs on (the brain runs beside it).
- Your OpenClaw image is glibc-based Linux with `bash` and `node`, as the
  official OpenClaw and AlphaClaw images are.
- A clone of this repository.

## 1. Run the brain

```sh
./kb setup --brain-only     # the knowledge repository and keys (docs/getting-started.md)
./kb up
```

## 2. Give your agent its own credential

```sh
./kb client add openclaw --name my-agent
```

It registers `my-agent` with the brain and prints what the container needs:
the brain's network, and the environment below. `./kb client secret my-agent`
prints its secret when you are ready to put it in your secret store; `./kb
client revoke my-agent` cuts it off later without touching anything else.

## 3. Add the client layer to your image

One line in your Dockerfile, pinned to the brain's Gbrain release (and, for a
reproducible build, its digest):

```dockerfile
COPY --from=ghcr.io/katabrainhub/katabrain-client:0.60.753.0 /opt/katabrain /opt/katabrain
```

[`Dockerfile.example`](Dockerfile.example) shows it in place. Until a release
is published, build the layer yourself and copy from that tag:

```sh
scripts/build-image.sh client katabrain-local/client:0.60.753.0
```

The layer's Gbrain release must be the brain's: they move together, so pull a
new layer when you update the brain. KataBrain's own agent image is built the
same way (`images/agent/Dockerfile`).

## 4. Join the brain's network and set the environment

The brain's OAuth issuer is `http://localhost:<port>`, so the client must reach
it under that name. Your container joins the brain's Docker network, and the
client starts a small relay that makes the brain `localhost:<port>` inside your
container. The database is on another network your container never joins.

[`compose.example.yaml`](compose.example.yaml) shows the service. The values
`kb client add` printed:

| Variable | Value |
|---|---|
| `GBRAIN_HOME` | a directory on your container's persistent volume, e.g. `/data/.katabrain` |
| `GBRAIN_REMOTE_ISSUER_URL` | `http://localhost:3131/` |
| `GBRAIN_REMOTE_MCP_URL` | `http://localhost:3131/mcp` |
| `GBRAIN_REMOTE_CLIENT_ID` | `gbrain_cl_…` |
| `GBRAIN_REMOTE_CLIENT_SECRET` | from `./kb client secret my-agent`, through your secret store |
| `KATABRAIN_BRAIN_RELAY` | `gbrain:3131` |

Use the port `kb` printed if it is not 3131. Keep the secret out of your image
and out of files in Git: the client also reads it from the Compose secret file
`/run/secrets/GBRAIN_REMOTE_CLIENT_SECRET`, so your entrypoint needs no change.

## 5. Wire it up, from inside the container

```sh
/opt/katabrain/bin/katabrain-openclaw-setup [workspace]
/opt/katabrain/bin/katabrain-verify
```

`katabrain-openclaw-setup` configures the thin client, copies the memory
contract, the governing-file rules and the two skills into your workspace (it
never overwrites a file you changed), loads the contract and the rules into
every session, points `AGENTS.md` at them,
and allowlists the thin client. It runs `openclaw` with your shell's
environment, so run it the way you run `openclaw` in that container. For
AlphaClaw:

```sh
env HOME=/data OPENCLAW_HOME=/data OPENCLAW_STATE_DIR=/data/.openclaw \
  OPENCLAW_CONFIG_PATH=/data/.openclaw/openclaw.json XDG_CONFIG_HOME=/data/.openclaw \
  /opt/katabrain/bin/katabrain-openclaw-setup /data/.openclaw/workspace
```

Restart the gateway so new sessions load the contract, then run
`katabrain-verify`. It checks the client, the environment, the relay, an
authenticated round trip with the brain and the OpenClaw wiring, and exits
non-zero if anything fails.

## 6. Try it

In your agent's chat:

> remember that my agent now uses KataBrain

and later:

> what do you know about my agent?

The page appears in your knowledge repository a minute after the capture, and
your terminals (`./kb client add claude-code`) see it too.

## A brain on another machine

The relay is for a brain on the same Docker host. A brain elsewhere must be
reached over HTTPS (Gbrain refuses a plain-HTTP issuer that is not
localhost); then set the two URLs to `https://…` and leave
`KATABRAIN_BRAIN_RELAY` unset. `./kb tunnel setup` provides that
([remote access](../../docs/remote-access.md)).

## Removing it

```sh
./kb client revoke my-agent
```

The credential stops working at once. Then drop the `COPY --from` line, the
environment, the allowlist entry (`openclaw approvals allowlist remove`), the
`hooks/katabrain/memory-contract/AGENTS.md` and
`hooks/katabrain/governance/AGENTS.md` entries of `bootstrap-extra-files`, and the KataBrain block in `AGENTS.md`.
