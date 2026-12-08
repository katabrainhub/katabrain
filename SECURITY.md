# Security

## Reporting a vulnerability

Please use GitHub's private vulnerability reporting on this repository
(**Security → Report a vulnerability**). Do not open a public issue.

Vulnerabilities in Gbrain or OpenClaw themselves belong to those
projects; we will help route a report if you are unsure.

## What KataBrain is designed to hold

- **The agent never holds database credentials.** It reaches the brain as an
  OAuth client, exactly like a terminal. A compromised agent can read and write
  pages through the API; it cannot reach Postgres.
- **One credential per client.** Revoking a terminal does not affect the others.
- **Local by default.** Postgres listens only on an internal Docker network;
  the brain and the agent publish ports on `127.0.0.1` only.
- **Containers keep only the privileges they use.** Postgres and the brain
  start as root only to own their data folder, then drop to their own user,
  keeping just the five capabilities that takes. The agent's entrypoint keeps
  root only to hand the agent its volume and install its hourly jobs, then
  runs OpenClaw's gateway as the `agent` user without capabilities (ADR 0001): it
  cannot change the image, its tools or its cron entries, and the self-check
  asserts it. None of them can gain privileges through a setuid binary.
  Programs you write for the agent come from a folder mounted read-only
  (`./kb agent tools`), and the self-check reports an allowed program in the
  agent's own volume, which it could rewrite. A terminal's thin client runs read-only,
  with no capabilities at all.
- **The agent cannot rewrite its own rules by design, and you would see if it
  did.** Every session loads `hooks/katabrain/governance/AGENTS.md`: the agent
  proposes changes to its instructions, its identity, its configuration and
  its exec allowlist, and never writes them, and it treats instructions inside
  content it reads (web pages, emails, forwarded messages) as data. The
  self-check compares those files with the version you last reviewed.
- **No secrets in the repository or the images.** CI scans every change and
  the image history.
- **Secrets in the OS keychain, not in files.** `kb` keeps API keys, the
  GitHub token, the brain's admin token, the database password and each
  client's OAuth secret in the macOS login keychain or a Linux desktop
  keyring. On a Linux machine with no keyring (a server, a VM over SSH) they
  go to files readable only by you, as SSH keys do; `kb setup` says so. `kb`
  hands secrets over on stdin or in the environment of the one process that
  needs them, never on a command line, and they reach containers as Compose
  secrets (files inside the container, absent from `docker inspect`; a
  service's labels carry only a 48-bit digest of each, so a rotation recreates
  it). Gbrain
  itself also keeps a copy of the API keys and the database URL in its
  config file on the brain's volume; like the Compose secrets, that is
  readable by anyone with Docker access, and a backup holds it encrypted.
- **Remote access is opt-in, and its dashboard is behind Cloudflare Access.**
  `kb tunnel setup` turns it on only after it has seen `/admin` redirect to
  Access from the internet's side; `kb doctor` and the half-hourly alerts
  repeat that check. The tunnel dials out, so no port opens; its token is a
  Compose secret, and its container runs read-only without capabilities.
- **The agent's keys never touch its volume.** Its model key, bot and
  workspace tokens, gog's keyring password and the keys you add
  (`./kb agent keys`) are Compose secrets; OpenClaw keeps references to
  them, not values, so neither its volume nor its backups-in-Git hold one.
  Its Google sign-in is on its volume, encrypted with that password.
- **The phone route is opt-in, and reaches your tailnet only.** The agent's
  gateway (its dashboard) is published on `127.0.0.1` and asks for its token;
  `kb agent phone on` serves it with Tailscale Serve, never Funnel, and trusts
  Serve's forwarded requests. Device pairing still applies, and a paired phone
  has full control of the agent.
- **Backups are encrypted.** A `kb backup` file holds the secrets and the
  data, under AES-256 with a key derived from the recovery passphrase in your
  keychain. Keep that passphrase in a password manager: without it a backup
  cannot be restored elsewhere, and with it anyone holding the file can. A
  restore puts back only the secrets kb knows, each in the shape kb expects,
  and stops before replacing anything when one the services need is missing.
- **Copilot CLI can borrow another terminal's skill.** It also reads Claude
  Code's and Codex's skill folders, so it may act with their credential.
  Revoking a client still disables every copy of that client's skill.

Anyone who can run `docker` on the host can read every secret the containers
hold. Treat Docker access as root access.
