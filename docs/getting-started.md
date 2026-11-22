# Getting started: the brain and Claude Code on macOS

About 20 minutes, most of it waiting for the first build. At the end Claude
Code captures to and recalls from your own brain.

## What you need

1. **Docker Desktop**, installed and running
   ([download](https://www.docker.com/products/docker-desktop/)). 8 GB of
   memory for Docker is plenty.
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

## 1. Set up

```sh
git clone https://github.com/katabrainhub/katabrain.git
cd katabrain
./kb setup --brain-only
```

`kb setup` checks Docker, asks for the repository and the three keys, and
checks each one with its provider as you paste it: a typo is caught here, not
an hour later in a log. Input is hidden. Everything secret goes into your
login keychain (look for items named *KataBrain (katabrain)* in Keychain
Access); the settings it writes under
`~/Library/Application Support/KataBrain/katabrain/` hold nothing secret.

Run it again whenever you like: press Enter to keep each stored value.

## 2. Start the brain

```sh
./kb up
```

The first run builds the brain image from Gbrain's source at the pinned
release (a few minutes), starts Postgres and the brain, clones your
knowledge repository, and turns on **managed persistence**: from then on every
page the brain writes is committed and pushed to your repository. Later runs
take seconds.

It ends with a self-check. Right after the first start, a warning that doctor
did not complete is expected: autopilot's first sync is still running. Give it
a few minutes; `./kb status` shows the brain catching up.

## 3. Connect Claude Code

```sh
./kb client add claude-code
```

This registers Claude Code with the brain as its own OAuth client, stores its
secret in the keychain, installs the `katabrain-memory` skill in
`~/.claude/skills`, and checks that Claude Code can read the brain. The skill's
thin client runs from the brain's own image, so there is nothing else to
install.

Now open Claude Code and try:

> remember that my KataBrain went live today

then, in a new session:

> what do you know about my KataBrain?

The first time, macOS asks whether the skill may read its keychain item:
choose **Always Allow**. A minute after the capture, the page appears in your
knowledge repository on GitHub.

## Day to day

| | |
|---|---|
| `./kb status` | what is running, how many pages, when the last sync ran |
| `./kb open brain` | Gbrain's dashboard, logged in with a single-use link |
| `./kb secrets` | which secrets are stored (never their values) |
| `./kb secrets rotate openai-api-key` | replace a key, then `./kb up` |
| `./kb down` / `./kb up` | stop and start; your data stays |
| `./kb compose logs -f gbrain` | the brain's log |

The brain listens on `http://localhost:3131` (or the next free port), on this
machine only. Remote access, the Telegram agent and more terminals are on the
[roadmap](../ROADMAP.md).

## Privacy, honestly

Your pages, the database and every credential stay on your machine and in
your GitHub repository. To embed and reason about your pages, their text is
sent to OpenAI (embeddings) and Anthropic (the dream cycle, query expansion),
under your own API keys and those providers' API terms.
