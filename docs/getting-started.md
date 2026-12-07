# Getting started: the brain and your terminals

About 20 minutes on macOS or Linux, most of it waiting for the first build. At
the end Claude Code, Codex or GitHub Copilot CLI captures to and recalls from
your own brain.

## What you need

1. **Docker.** On macOS, Docker Desktop, installed and running
   ([download](https://www.docker.com/products/docker-desktop/)). On Linux,
   Docker Engine with the Compose plugin
   ([install](https://docs.docker.com/engine/install/)), and your user in the
   `docker` group (`sudo usermod -aG docker $USER`, then log in again).
   Docker needs about 3 GB of memory for the brain alone and 7 GB with the
   Telegram agent; Docker Desktop's default, half of the machine's memory, is
   enough on a 16 GB Mac (Settings → Resources).
2. **A private GitHub repository for your knowledge.** Your brain keeps every
   page as Markdown in it, so it is also your backup and your way out. Create
   it on GitHub with **Add a README** ticked: an empty repository has no
   branch to clone.
3. **A GitHub token for that repository only.** GitHub → Settings → Developer
   settings → Fine-grained tokens → Generate new token:
   - Repository access: **Only select repositories**, and pick the one above.
   - Permissions: **Contents: Read and write** (Metadata: Read-only is added
     for you).
4. **An OpenAI API key** ([platform.openai.com](https://platform.openai.com/api-keys)).
   The brain uses it for embeddings, which cost cents a month for a personal
   brain.
5. **An Anthropic API key** ([console.anthropic.com](https://console.anthropic.com/settings/keys)).
   The brain uses it to expand queries and for the dream cycle that links and
   summarizes your pages overnight.
6. On Linux: `curl` and `openssl` (installed almost everywhere), and for a
   desktop keyring `secret-tool` (`sudo apt install libsecret-tools` on Debian
   and Ubuntu).

## 1. Set up

```sh
git -c advice.detachedHead=false clone --branch v0.2.11 https://github.com/katabrainhub/katabrain.git
cd katabrain
./kb setup --brain-only
```

`kb setup` checks Docker, asks for the repository and the three keys, and
checks each one with its provider as you paste it: a typo is caught here, not
an hour later in a log. Input is hidden. Run it again whenever you like: press
Enter to keep each stored value.

Where secrets go:

| Machine | Store |
|---|---|
| macOS | your login keychain (items named *KataBrain (katabrain)* in Keychain Access) |
| Linux desktop | your keyring (GNOME Keyring, KWallet), through `secret-tool` |
| Linux without a keyring (a server, a VM over SSH) | files readable only by you, under `~/.config/katabrain/katabrain/secrets/`, like SSH keys |

The settings `kb` writes (`~/Library/Application Support/KataBrain/` on macOS,
`~/.config/katabrain/` on Linux) hold nothing secret.

## 2. Start the brain

```sh
./kb up
```

The first run builds the brain image from Gbrain's source at the pinned
release (a few minutes), starts Postgres and the brain, clones your
knowledge repository, and turns on **managed persistence**: from then on every
page the brain writes is committed and pushed to your repository. Later runs
take seconds.

It ends with a self-check. On a first start it waits, up to three minutes, for
the brain's first maintenance pass; `./kb status` shows the same check later.

## 3. Connect your terminals

One command per terminal; each gets its own credential, which you can revoke
without touching the others:

```sh
./kb client add claude-code    # Claude Code: ~/.claude/skills
./kb client add codex          # Codex: ~/.agents/skills
./kb client add copilot        # GitHub Copilot CLI: ~/.copilot/skills
```

Each registers the terminal with the brain as its own OAuth client, stores its
secret where `kb setup` put the others, installs the `katabrain-memory` skill
in that terminal's skill folder, and checks that the terminal can read the
brain. The skill runs the thin client from the brain's own image, so there is
nothing else to install.

Now open the terminal and try:

> remember that my KataBrain went live today

then, in a new session:

> what do you know about my KataBrain?

On macOS, the first call asks whether the skill may read its keychain item:
choose **Always Allow**. A minute after the capture, the page appears in your
knowledge repository on GitHub. Restart a terminal that was already open, or
run `/skills reload` in Copilot, so it picks up the new skill.

Copilot CLI also reads the skill folders of Claude Code (`~/.claude/skills`)
and Codex (`~/.agents/skills`). With those set up too, Copilot may use their
copy of the skill, so its captures carry that terminal's credential.

### Claude Desktop and Cowork (macOS)

Quit Claude Desktop first (Claude → Quit Claude): it reads its MCP servers
only when it starts. Then:

```sh
./kb client add claude-desktop
```

It registers Claude Desktop as its own client, like a terminal, and adds a
`katabrain` server to Desktop's config
(`~/Library/Application Support/Claude/claude_desktop_config.json`; the file
as it was is kept beside it as `.katabrain-backup`). The server is the thin
client's stdio bridge: Claude Desktop starts it on this machine, and each
tool call goes to your brain with that client's credential, so nothing is put
on the internet. Its first check asks for the keychain item: choose
**Always Allow**.

Reopen Claude Desktop. Chats and the Cowork sessions it runs on this Mac now
have the brain's everyday tools (Gbrain's starter set): `remember` and
`recall`, `search` and `query`, and reading and writing pages (`get_page`,
`put_page`, `edit_page`). Deleting pages and administering the brain stay
with this machine (`./kb gbrain`). Cowork sessions that run in Anthropic's
cloud, and Claude on the web, cannot start a server on your Mac, so they
don't get these tools.

`./kb client revoke claude-desktop` cuts it off and removes only kb's entry
from the config.

## Day to day

| | |
|---|---|
| `./kb status` | what is running, how many pages, when the last sync ran |
| `./kb client list` | the terminals with access, as the brain sees them |
| `./kb client revoke codex` | cut one terminal off: in the brain first, then its secret and skill |
| `./kb open brain` | Gbrain's dashboard, logged in with a single-use link |
| `./kb backup` | everything in one encrypted file; `./kb backup schedule` for nightly ([backups](backups.md)) |
| `./kb restore --test FILE` | proves a backup restores, without touching your brain |
| `./kb update` | the newest release, with a backup first and a rollback if it fails ([updates](updates.md)) |
| `./kb doctor` | everything checked in one pass; `./kb doctor --fix` repairs what it can |
| `./kb tunnel setup` | remote access on your own hostname, through a Cloudflare Tunnel ([remote access](remote-access.md)) |
| `./kb secrets` | which secrets are stored (never their values) |
| `./kb secrets rotate openai-api-key` | replace a key, then `./kb up` |
| `./kb uninstall` | remove this brain from the machine; your GitHub repository and backups stay |
| `./kb down` / `./kb up` | stop and start; your data stays |
| `./kb gbrain <command>` | Gbrain's own CLI inside the brain, e.g. `./kb gbrain sources list` |
| `./kb openclaw <command>` | OpenClaw's CLI inside the agent, e.g. `./kb openclaw status` |
| `./kb compose logs -f gbrain` | the brain's log |

The brain listens on `http://localhost:3131` (or the next free port), on this
machine only. On a Linux server, `./kb open brain` prints the login link; open
it from your own machine through `ssh -L 3131:localhost:3131 <server>`.

To talk to your brain from Telegram, add the agent:
[the Telegram agent](telegram-agent.md). To reach the brain from elsewhere,
on a hostname of yours with its dashboard behind Cloudflare Access:
[remote access](remote-access.md).

## Privacy, honestly

Your pages, the database and every credential stay on your machine and in
your GitHub repository. To embed and reason about your pages, their text is
sent to OpenAI (embeddings) and Anthropic (the dream cycle, query expansion),
under your own API keys and those providers' API terms.
