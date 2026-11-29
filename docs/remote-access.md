# Remote access

By default nothing is on the internet: the brain answers on this machine only
(`http://localhost:3131`), and the agent reaches Telegram by polling.
Remote access puts it on a hostname of yours, `https://brain.example.com`,
through a [Cloudflare Tunnel](https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/):

- the tunnel dials out from this machine, so no port opens on your router and
  nothing listens on a public address;
- Cloudflare terminates HTTPS with its own certificate for your hostname;
- the brain's dashboard (`/admin`) stays behind
  [Cloudflare Access](https://developers.cloudflare.com/cloudflare-one/policies/access/),
  so only you can reach it from outside. kb refuses to turn remote access on
  until it has seen that, and keeps checking it.

What stays open to the internet are the OAuth endpoints every client needs
(`/token`, `/.well-known/…`), the MCP endpoint (`/mcp`, which needs a valid
OAuth token) and `/health`. Registering new clients over the network is off;
only `./kb client add` registers them.

You need a Cloudflare account with a domain on it (the free plan is enough).

## Turn it on

```sh
./kb tunnel setup
```

It asks for the hostname and the tunnel's token, then shows two steps to do in
the [Zero Trust dashboard](https://one.dash.cloudflare.com/):

1. **The tunnel.** Networks → Tunnels → Create a tunnel → Cloudflared. Name
   it (e.g. `katabrain`), and copy the token from the install command (the
   long string after `--token`); paste it into `kb`. Then, under the tunnel's
   **Public hostnames**, add your hostname with service type **HTTP** and URL
   **`gbrain:3131`** (your brain's port; `kb` prints the exact value).
2. **Access.** Access → Applications → Add an application → Self-hosted.
   Domain: your hostname; path: **`admin`**. Add a policy that allows only you,
   for example *Emails* → your address (Cloudflare e-mails you a one-time code
   at login).

Press Enter in `kb` when both are done. It then starts the tunnel and checks,
from the internet's side:

- `https://<hostname>/health` answers;
- `/admin/` and `/admin/api/stats` redirect to Cloudflare Access.

If either fails, kb stops the tunnel and changes nothing; fix the dashboard
and run `./kb tunnel setup` again (it remembers the hostname and token). When
both pass, kb moves the brain to `https://<hostname>`: it restarts the brain
and the agent, and points every terminal there. Then it checks that the
brain's OAuth issuer is the new address.

## What changes once it is on

The brain's OAuth issuer is now `https://<hostname>`, and every client reaches
the brain there, this machine's terminals and the agent included: Gbrain's
clients get their tokens from the issuer the brain advertises. So the brain
works for its clients only while the tunnel is up. `./kb up` starts the tunnel
before the agent, and the half-hourly alerts say when it is down.

`./kb open brain` still opens the dashboard on this machine, without Access.
From elsewhere, `https://<hostname>/admin/` asks you to log in to Access
first, then to the brain.

## Keep it safe

```sh
./kb tunnel check   # the checks above, again
```

`./kb doctor` runs the same checks, and so do the half-hourly alerts
(`./kb notify schedule`): if the Access application is deleted or its path
changed, the next alert tells you that the dashboard is reachable from the
internet.

A backup holds the tunnel's token like any other secret. Restoring it on a
new machine starts the same tunnel there: stop the old machine first, or both
answer for the hostname.

## Turn it off

```sh
./kb tunnel off
```

This stops the tunnel, deletes its token, and moves the brain and its
terminals back to `http://localhost:<port>`. Then delete the tunnel, its
public hostname and the Access application in the Cloudflare dashboard.

## Gmail push for the agent (optional)

Nothing about the agent is on the internet by default, and nothing needs to
be: Telegram reaches it by polling, a connection the agent opens itself. kb
does not set up Gmail either. This section is for when you turn on AlphaClaw's
Gmail watch yourself and want the agent to react to new mail as it arrives
(without push, it still reads mail when you ask).

Push needs exactly one inbound request. Google Pub/Sub POSTs each notification
to `https://agent.example.com/gmail-pubsub?token=<push token>`; AlphaClaw
checks the token and hands the message to a local process, which calls the
agent's `/hooks/gmail` on localhost. Nothing else of the agent may be
reachable: not its dashboard, its API or `/hooks`, which a password or a token
would then be all that guards.

It runs on the same tunnel, so remote access for the brain must be on first.
Then, in the Cloudflare dashboard:

1. **One path through the tunnel.** Under the tunnel's public hostnames (or
   *Published application routes*), add `agent.example.com` with **path
   `^/gmail-pubsub$`**, type **HTTP**, URL **`agent:3000`**. Every other path
   gets the tunnel's 404.
2. **Everything else blocked at the edge.** Security → WAF → Custom rules →
   Create rule, action **Block**, expression:

   ```
   (http.host eq "agent.example.com" and not (http.request.method eq "POST"
     and http.request.uri.path eq "/gmail-pubsub"
     and any(http.request.uri.args.names[*] == "token")))
   ```

   Do not put an Access application on this hostname: Pub/Sub cannot log in.
3. **The watch.** In the agent's dashboard (`./kb open agent`), General →
   Google → 🔔 Gmail: turn it on, and create the Pub/Sub push subscription
   with the endpoint AlphaClaw shows.

Check from any machine:

```sh
A=agent.example.com
curl -s -o /dev/null -w '%{http_code}\n' "https://$A/"                                  # 403
curl -s -o /dev/null -w '%{http_code}\n' -X POST "https://$A/gmail-pubsub"              # 403 (no token)
curl -s -o /dev/null -w '%{http_code}\n' -X POST "https://$A/gmail-pubsub?token=wrong"  # 401
```

The last one is AlphaClaw refusing the token: the path works. To turn push
off, delete the WAF rule and the public hostname, and stop the watch.
