# Security

## Reporting a vulnerability

Please use GitHub's private vulnerability reporting on this repository
(**Security → Report a vulnerability**). Do not open a public issue.

Vulnerabilities in Gbrain, AlphaClaw or OpenClaw themselves belong to those
projects; we will help route a report if you are unsure.

## What KataBrain is designed to hold

- **The agent never holds database credentials.** It reaches the brain as an
  OAuth client, exactly like a terminal. A compromised agent can read and write
  pages through the API; it cannot reach Postgres.
- **One credential per client.** Revoking a terminal does not affect the others.
- **Local by default.** Postgres listens only on an internal Docker network;
  the brain and the agent publish ports on `127.0.0.1` only.
- **No secrets in the repository or the images.** CI scans every change and
  the image history.
- **No secrets in files on your machine.** `kb` keeps API keys, the GitHub
  token, the brain's admin token, the database password and each client's
  OAuth secret in the login keychain. It hands them over on stdin or in the
  environment of the one process that needs them, never on a command line,
  and they reach containers as Compose secrets (files inside the container,
  absent from `docker inspect`).

Anyone who can run `docker` on the host can read every secret the containers
hold. Treat Docker access as root access.
