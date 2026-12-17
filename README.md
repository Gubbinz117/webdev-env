# webdev-env: Claude Code dev environment on Portainer

A generic, project-agnostic dev container for web services, running on an
**Ubuntu server with Docker and Portainer**. After a one-off setup you just
**chat with Claude** from the Claude app or claude.ai. Claude does the work,
commits, and when you say so, releases a new version. You tap once to
deploy, then open the app to evaluate it. The same conversation carries on
after any restart or redeploy.

Claude can reach the public internet, but **not your internal network**. The
only exceptions are the exact `ip:port` pairs you list in `LAN_ALLOW`.

This repo holds only the environment. It's **project-agnostic**: every project
runs its own copy, deployed as a separate Portainer stack from the **same
image and the same Compose file**, with only that project's environment
variables changed. Each project keeps its own repo, release stack, Claude chat
and volumes.

Throughout this guide, `<project>` is the project's short name (e.g.
`benchmarkingapp`). Its dev stack is `<project>-dev`, and its release stack is
`<project>`.

| | Command line? |
|---|---|
| **Part A: one-time setup** (per server, then per project) | Yes, a handful of copy-paste commands on the server |
| **Part B: everyday use** | **No.** Chat, plus taps in the GitHub app and Portainer |
| **Part C: occasional maintenance** (restores, checks) | Rarely, copy-paste on the server |

---

## How it fits together

```
Ubuntu server (Docker + Portainer)
└── Stack "<project>-dev"   (one per project, all from the same image + compose)
    ├── netguard  owns the network namespace; only container with NET_ADMIN
    │             firewall: internet ✔  LAN/Docker host ✘  LAN_ALLOW ip:port ✔
    │             publishes ports 2222 (SSH) and 8000-8009 (dev servers)
    ├── devenv    (shares netguard's network; no NET_ADMIN, so it can't change the rules)
    │     tini → entrypoint → sshd :2222
    │                       └ tmux "claude" → claude --continue --remote-control
    │     volumes:  home → /home/dev        Claude Code, login, chats, toolchains
    │               workspace → /workspace  git repos
    │               backups → /backups      daily archives (/srv/devenv/backups on the host)
    └── buildkit  (shares netguard's network; listens on 127.0.0.1:1234; builds release images)

Release stack "<project>" (separate): one service, image pinned in
deploy/portainer-stack.yml on the `release` branch, one /data volume
```

### What persists across a redeploy

| Survives (volume) | Rebuilt every start |
|---|---|
| Claude Code and its auto-updates (`~/.local`) | The OS layer, from the image |
| Claude login, settings, **chat transcripts** (`~/.claude`, `~/.claude.json`) | apt packages, reinstalled from `~/.devenv/apt-packages.txt` |
| Toolchains installed with mise (`~/.local/share/mise`) | Firewall rules (netguard reapplies them) |
| Caches, git config, buildx builder config | tmux and Claude, restarted with `--continue` |
| SSH host keys (`~/.devenv/sshd`) | `/run/devenv/env` (env snapshot, tmpfs) |
| All repos in `/workspace`, BuildKit cache | |

Named volumes survive **Update the stack**, **Pull and redeploy**, restarts,
image updates and reboots. They live on this machine under
`/var/lib/docker/volumes/<stack>_<name>`. They're only lost if you remove them
yourself, prune them while the stack is deleted, or **rename the stack**: the
stack name is part of the volume names, so a new name means new, empty volumes.
Deleting a stack on its own leaves its volumes in place.

### How the chat survives a redeploy
1. Claude Code runs as an **interactive** session in tmux with
   `--remote-control`, so it appears in the Claude app's Code session list.
2. Its transcript is saved under `~/.claude/projects/` on the home volume.
3. On restart, `devenv-claude-loop` runs `claude --continue --remote-control`.
   That reloads the transcript and **reconnects to the same Remote Control
   session**, so the chat in the app simply carries on.
4. If the session doesn't reappear in the app, restart the container from
   Portainer. If it still doesn't, open the Portainer console, run
   `devenv attach` and type `/remote-control`. The full history is kept.

Interactive mode is used rather than `claude remote-control` server mode.
Server mode can only resume a session for about four hours after it stops,
and it exits after roughly 10 minutes without network.

---

# Part A: One-time setup

Everything here is done **on the Ubuntu server itself**: commands in its
Terminal, and Portainer (`https://localhost:9443`) and GitHub in its browser.

Steps 0–1 are **once per server**. Steps 2–5 are **once per project**. For
the second and later projects, follow the short checklist in *Adding another
project*, which reuses everything from the first.

## 0. Server prerequisites

You need Ubuntu with Docker Engine and Portainer (already the case), plus
`git`, `unzip` and the GitHub CLI on the host for the one-off setup. This
installs them from Ubuntu and GitHub's official apt repo, then signs `gh` in.
`gh` prints a code and opens (or prints) a link to approve it in the browser:

```bash
sudo apt-get update && sudo apt-get install -y git unzip curl && sudo mkdir -p -m 755 /etc/apt/keyrings && curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg | sudo tee /etc/apt/keyrings/githubcli-archive-keyring.gpg >/dev/null && sudo chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" | sudo tee /etc/apt/sources.list.d/github-cli.list >/dev/null && sudo apt-get update && sudo apt-get install -y gh && sudo usermod -aG docker "$USER" && gh auth login --hostname github.com --git-protocol https --web
```

This also adds you to the `docker` group, so the guide's `docker` commands work
without `sudo`. That takes effect after you log out and back in; until then,
run `newgrp docker` in a Terminal first. That's also the fix for "permission
denied while trying to connect to the Docker daemon socket".

> **If gh warns that it's requesting an expiring token** and asks how to
> proceed, choose **Set up gh as your Git credential helper (recommended)**.
> gh renews the token itself, and step 1 pushes over HTTPS, so git has to get
> the token from gh. "Continue without it" would make pushes from the server
> start failing within hours. You don't need SSH or a non-expiring token. This
> only affects git on the server, not inside the dev containers.

### Allow the image builder (Ubuntu 23.10 and later)

Ubuntu blocks the user namespaces that rootless BuildKit needs, unless an
AppArmor profile allows them. Create the `devenv-buildkit` profile once per
server. The stack's `buildkit` service uses it, and AppArmor loads it again on
every boot:

```bash
printf '%s\n' 'abi <abi/4.0>,' 'include <tunables/global>' '' 'profile devenv-buildkit flags=(unconfined) {' '  userns,' '}' | sudo tee /etc/apparmor.d/devenv-buildkit >/dev/null && sudo apparmor_parser -r /etc/apparmor.d/devenv-buildkit && echo "devenv-buildkit profile loaded"
```

Without it, `buildkit` restarts in a loop, and its log shows `fork/exec
/proc/self/exe: permission denied` mentioning
`apparmor_restrict_unprivileged_userns`.

## 1. Put this repo on GitHub and publish the image

On the server, download `webdev-env.zip` from the chat. Your browser saves it
to `~/Downloads`. Then run this in a Terminal. It finds the newest
`webdev-env*.zip` in Downloads (or your home folder), creates `~/src`, unzips
into `~/src/webdev-env`, sets your git name and email from your GitHub
account (using GitHub's private `noreply` address) and pushes it:

```bash
Z=$(ls -t ~/Downloads/webdev-env*.zip ~/webdev-env*.zip 2>/dev/null | head -1) && echo "Using $Z" && mkdir -p ~/src && cd ~/src && unzip -o "$Z" && cd webdev-env && git config --global user.name "$(gh api user -q '.name // .login')" && git config --global user.email "$(gh api user -q .id)+$(gh api user -q .login)@users.noreply.github.com" && git init -b main && git add . && git commit -m "webdev-env: initial" && gh repo create webdev-env --public --source . --push && sleep 15 && gh run watch "$(gh run list -R "$(gh api user -q .login)/webdev-env" -L1 --json databaseId -q ".[0].databaseId")" -R "$(gh api user -q .login)/webdev-env" --exit-status
```

The `Publish webdev-env` workflow builds `ghcr.io/<you>/webdev-env:edge` from
`main`, and rebuilds weekly for base-image security fixes. Use `:edge` while
you're testing the first project. Once it's green, make the package public. It contains no secrets, and public means Portainer needs no
registry login:

```bash
xdg-open "https://github.com/users/$(gh api user -q .login)/packages/container/webdev-env/settings" 2>/dev/null || echo "Open: https://github.com/users/$(gh api user -q .login)/packages/container/webdev-env/settings  → Change visibility → Public"
```

> **Run this step only once.** The repo then exists on GitHub, so running it
> again fails with "already exists". To apply a newer `webdev-env.zip`, download
> it and run:
>
> ```bash
> Z=$(ls -t ~/Downloads/webdev-env*.zip ~/webdev-env*.zip 2>/dev/null | head -1) && echo "Using $Z" && cd ~/src && unzip -o "$Z" && cd webdev-env && rm -rf rootfs/usr/local/share/devenv/templates/__pycache__ && git add -A && git commit -m "Update webdev-env" && git push && sleep 15 && gh run watch "$(gh run list -L1 --json databaseId -q '.[0].databaseId')" --exit-status
> ```
>
> Then **Pull and redeploy** each dev stack in Portainer.

**Once the environment works well, freeze it as version 1.** On github.com,
open the `webdev-env` repo → **Releases** → **Draft a new release** →
Choose a tag `v1.0.0` → Create → **Publish release**. The workflow then also
publishes `:1.0.0`, `:1.0` and `:1`. Set every project's `DEVENV_IMAGE` to
`ghcr.io/<you>/webdev-env:1` (see *Versions and updates* in Part B).

## 2. Make a GitHub token for the agent

GitHub → Settings → Developer settings → **Fine-grained tokens** → Generate:
- Repository access: **only** this project's repo
- Permissions: Contents **RW**, Pull requests **RW**, Workflows **RW**,
  Actions **RW** (lets Claude start the release workflow when you tell it to),
  Metadata **R**
- Expiry: 90 days (put a reminder in your calendar to rotate it)

**Optional: read access to other private repos** (reference code, shared
libraries, your other projects). For each one, create another fine-grained
token with Repository access set to just those repos, and permissions
**Contents: Read** and Metadata: Read, nothing else. List them in
`GH_READ_TOKENS`, comma-separated, as `owner/repo=TOKEN` for one repo or
`owner=TOKEN` for everything that token can see under that owner. An exact
repo entry beats an owner entry. Git picks the right token automatically.
Claude treats these repos as reference-only and never pushes to them, and
the read-only token enforces that.

Optional: if you want Claude to push release images straight from the
container, create a **classic** token with `write:packages` only, and use it as
`REGISTRY_TOKEN`. Without it, the GitHub Actions template builds images when
Claude tags a version.

## 3. Deploy the dev stack in Portainer

Portainer → Stacks → **Add stack** → name `<project>-dev` →
**Repository** → `https://github.com/<you>/webdev-env`, compose path
`docker-compose.yml`.

Under **Environment variables → Advanced mode**, paste `stack.env.example` and
fill it in. At a minimum set `DEVENV_IMAGE`, `PROJECT_NAME`, `GIT_REPO_URL`,
`GH_TOKEN` and `DEV_HOST`. `LAN_ALLOW` can stay empty for now (see *Network isolation* in Part C). For
`BACKUP_TARGET`, use `/srv/devenv/backups` after creating it once (see
*Backups* in Part C). Leave `APP_URL` until step 5. Then **Deploy the stack**.

> Don't set `ANTHROPIC_API_KEY` or `CLAUDE_CODE_OAUTH_TOKEN`. Remote Control
> only works with a claude.ai subscription login, and refuses API keys and
> `setup-token` tokens.

Check all three containers are up and netguard applied the firewall:

```bash
S=<project>-dev && docker ps --filter "label=com.docker.compose.project=$S" --format 'table {{.Names}}\t{{.Status}}' && docker logs ${S}-netguard-1 2>&1 | grep -E 'LAN blocked|Ready|FATAL'
```

## 4. First sign-in (once per stack)

This is the only time you need to be at a terminal for Claude itself. In
**Portainer → Containers → `<project>-dev-devenv-1` → Console**, set
User `dev` and Command `/bin/bash`, then Connect. Or use the server shell with
the commands below.

Sign Claude Code in to your claude.ai account. Open the URL it prints on any
device, approve, and paste the code back (in the Portainer console, just type `devenv login`):

```bash
docker exec -it -u dev <project>-dev-devenv-1 bash -lc 'devenv login'
```

Then attach to the always-on Claude session (`devenv attach` in the Portainer
console) and answer its one-time prompts:
trust the folder and **Enable Remote Control → y** (and the
`bypassPermissions` warning, if you chose that mode). Detach with **Ctrl-b
d**, and Claude keeps running:

```bash
docker exec -it -u dev <project>-dev-devenv-1 bash -lc 'devenv attach'
```

On a Team or Enterprise plan, an Owner must have Remote Control turned on for
the organisation.

**Optional SSH** (e.g. VS Code Remote-SSH from your PC): put your public key
in `SSH_AUTHORIZED_KEYS`, redeploy, then `ssh -p 2222 dev@192.168.4.92`.
Ports 2222 and 8000–8009 are published on the server's LAN address. Don't
forward them on your router. Docker-published ports bypass UFW on Ubuntu,
so UFW won't block them either.

## 5. Release setup (once per app)

Do this after the first release exists. In the chat, ask Claude: *"Set up the
release workflow and stack file, and make a first 0.1.0 release."* It adds
`deploy/portainer-stack.yml`, the build and promote workflows, and the 0.1.0
tag and image. Then do steps a–c below once, and add the Portainer stack.

Each app repo has `deploy/portainer-stack.yml`, with the release image tag
pinned in it. The `release` branch is what's live. Claude moves it **only when
you tell it to release**, and you confirm with a tap on a permission prompt.

```
Claude: build + push ghcr.io/<owner>/<repo>:1.4.0
     → bump image: in deploy/portainer-stack.yml on main, tag v1.4.0
     → tells you "1.4.0 is ready"
You:    "release 1.4.0" (in chat) → tap Allow on the permission prompt
Claude: runs the Promote release workflow and watches it
Action: checks tag, stack file and image all agree → moves `release` to v1.4.0
Portainer: sees `release` changed → pulls stack file + image → redeploys
```

### One-time GitHub setup per app repo

**a. Deploy key, environment and `release` branch.** Run on the server. Set
`R` to the repo and `V` to an existing release tag, without the `v`. The
command creates the key, stores its private half only as a `production`
environment secret, creates the branch, and deletes the local key files:

```bash
R=<owner>/<repo> V=0.1.0 && K=$(mktemp -d) && ssh-keygen -q -t ed25519 -N '' -C release-promoter -f $K/rk && gh repo deploy-key add $K/rk.pub -R $R -w -t release-promoter && gh api -X PUT repos/$R/environments/production >/dev/null && gh secret set RELEASE_DEPLOY_KEY -R $R --env production < $K/rk && gh api -X POST repos/$R/git/refs -f ref=refs/heads/release -f sha=$(gh api repos/$R/commits/v$V -q .sha) >/dev/null && rm -rf $K && echo done
```

**b. Environment** → repo Settings → Environments → `production`:
- **Required reviewers**: leave empty, so Claude can deploy when you say so.
  (Optional hard gate: add yourself. Every deploy then also needs an Approve
  tap in the GitHub app.)
- **Deployment branches and tags**: Selected → `main`.

**c. Ruleset** → Settings → Rules → Rulesets → New branch ruleset `release-lock`:
- Target: branch `release`. Enforcement: **Active**.
- Rules: **Restrict updates** and **Restrict deletions**. Leave "Block force
  pushes" off, because rollbacks need it.
- Bypass list: **only** the `release-promoter` deploy key. Don't add
  Repository admin: the agent's token acts as you, so admin bypass would let
  it deploy.

When you approve a run, glance at the run's commit. The agent's token can edit
workflows on `main`, so if `promote-release.yml` itself changed, read the
change before you approve.

### One-time Portainer setup per app
Stacks → Add stack, named `<project>`:
- **Repository**: the app repo URL, reference `refs/heads/release`, compose
  path `deploy/portainer-stack.yml`.
- Private repo: turn on **Authentication** with a fine-grained token that has
  read-only Contents access to that repo.
- **GitOps updates**: on, mechanism **Polling**, interval **5m**, and turn on
  **Re-pull image**. (Webhooks won't work, because GitHub can't reach Portainer
  on your home network.)
- Environment variables: paste `deploy/stack.env.example` and fill in the secrets.
- Private image: Portainer → Registries → add ghcr.io with a classic token
  that has `read:packages`, or make the package public.

Then set `APP_URL` in the dev stack to this app's address. Add the same
`ip:port` to `LAN_ALLOW` if you want Claude to confirm each release came up.

---

## Adding another project

Nothing to build or copy: same image, same Compose file, different variables.

1. **Repo**: create the project's GitHub repo. An empty one is fine; Claude
   fills it in.
2. **Token**: make a fine-grained token for **just that repo** (same
   permissions as step 2).
3. **Stack**: Portainer → Stacks → **Add stack** → name `<project>-dev`. Then either:
   - **Repository** → `https://github.com/<you>/webdev-env`, reference
     `refs/tags/v1.0.0` (or `refs/heads/main`), compose path `docker-compose.yml`, or
   - **Web editor** → paste `docker-compose.yml` from the repo.
4. **Variables**: paste your saved filled-in `stack.env.example`, then
   change only **section 1**: `PROJECT_NAME`, `GIT_REPO_URL`,
   `CLAUDE_SESSION_NAME`, `GH_TOKEN`, the next free `SSH_PORT` /
   `DEV_PORTS_HOST` block, plus `APP_URL`, `LAN_ALLOW` and `GH_READ_TOKENS`
   if this project needs them. **Deploy the stack**.
5. **Sign in once** (step 4): Portainer → Containers → `<project>-dev-devenv-1`
   → Console → `devenv login`, then `devenv attach` to accept the two
   prompts. Each project has its own home volume, so it has its own login and chat.
6. **First release**: in the new chat, say *"Set up the release workflow and
   stack file and make a first 0.1.0 release"*. Then do step 5's one-time
   GitHub and Portainer setup for this repo.

Projects are isolated from each other: separate volumes, separate network
namespaces (the firewall blocks container-to-container traffic too) and
separate tokens.

---

## Removing a project, and bringing it back later

A project's **GitHub repo is its only durable home**. Claude keeps everything
needed to rebuild the environment and carry on in the repo:

| In the repo | What it restores |
|---|---|
| `mise.toml` | Exact toolchain versions (Python, Node, …) |
| `.devenv/apt-packages.txt` | System packages the project needs |
| `.devenv/setup.sh` | Dependencies, dev database and any other bootstrap. Runs automatically in a new container |
| `CLAUDE.md`, `docs/HANDOVER.md` | Claude's context: how to work on it, current state, decisions, next steps, your preferences |
| `.devenv/stack.env` | This project's dev-stack settings (no secrets), ready to paste into Portainer |
| `deploy/…` | The release stack, unaffected either way |

**To remove it** (no command line):
1. In the chat, say **"Archive this project, I'm going to delete the
   environment."** Claude updates the handover notes and settings file, pushes
   every branch and tag, then runs `devenv archive-check` until it reports
   **SAFE**: nothing exists only in the container. It tells you when it's done.
2. Portainer → Stacks → `<project>-dev` → **Delete this stack**.
3. Portainer → Volumes → filter `<project>-dev_` → select `home`, `workspace`
   and `buildkit` → **Remove**. Backups in `/srv/devenv/backups` are kept.
4. Optional: revoke the project's `GH_TOKEN` on GitHub. The release stack
   `<project>` is separate. Leave it running, or delete it too.

You lose only the old chat history and caches. The last nightly archive is
still in `/srv/devenv/backups`, so you can even get the old chat back.

**To bring it back:** follow *Adding another project* from step 2. For step 4,
paste your shared settings plus the repo's `.devenv/stack.env`, then add the
tokens. On first start, the container clones the repo, installs the
toolchains and system packages, and runs `.devenv/setup.sh`. In the new chat,
Claude reads `CLAUDE.md` and `docs/HANDOVER.md` and tells you where things
stand. To bring back the old chat as well, restore the last archive (see
*Backups and restores*) before you start chatting.

---

# Part B: Everyday use (no command line)

## The loop

```
 You (chat)        "Add a filter for council family groups to the Gold viewer"
 Claude            does the work, runs tests and a local image build, reports back
 You (chat)        "Release it"
 Claude            pushes, publishes ghcr.io/…:1.5.0, writes the changelog, replies:
                   "1.5.0 is ready. Here's what changed. Say 'release 1.5.0' to deploy."
 You (chat)        "release 1.5.0", then tap Allow on the permission prompt
 Claude            runs Promote release and watches it go green
 Portainer         notices within ~5 min, pulls 1.5.0, redeploys
 Claude            (if APP_URL is in LAN_ALLOW) "1.5.0 is live at http://192.168.4.92:8100"
 You (browser)     evaluate it; the version shows in the app. Then back to chat with feedback
```

Claude works in batches and only pushes or releases when you ask. It keeps
you updated in chat, and never asks you to run commands.

## Things you might want, and how

| You want to… | Do this |
|---|---|
| Talk to Claude | Claude app → **Code** → the session named by `CLAUDE_SESSION_NAME` |
| Get permission prompts as phone notifications | In the chat, send `/config` and turn on **Push when actions required** (once) |
| Try the latest work | Say "release it", then follow Claude's tap-by-tap reply |
| Roll back | Say "roll back to 1.4.0" and tap Allow, or run **Promote release** yourself in the GitHub app with the older version |
| Start a fresh conversation | Say "start a new conversation". Claude runs `devenv claude new`; the session restarts and the old one stays saved |
| Check the environment | Ask "what's the environment status?" |
| Give Claude access to something on your network | Portainer → Stacks → `<project>-dev` → Editor → add `ip:port` to `LAN_ALLOW` → **Update the stack** |
| Let Claude read another private repo | Make a read-only token for it, then Portainer → Stacks → `<project>-dev` → Environment variables → add `owner/repo=TOKEN` to `GH_READ_TOKENS` → **Update the stack** |
| Change a setting or token | Portainer → Stacks → the stack → Environment variables → edit → **Update the stack** |
| Chat stuck or session missing from the app | Portainer → Containers → `<project>-dev-devenv-1` → **Restart**. The same conversation comes back |
| Get the latest environment fixes | Portainer → Stacks → `<project>-dev` → **Pull and redeploy**. That pulls the newest `:1.x`, and nothing is lost |
| Put a project away | Say "archive this project", wait for **SAFE**, then delete the stack and its volumes in Portainer (see *Removing a project*) |
| Bring a project back | New stack, same image and Compose file, paste the repo's `.devenv/stack.env` plus tokens, sign in once. Claude picks up from `docs/HANDOVER.md` |
| See what's running / resource use | Portainer → Containers → the container → **Stats** / **Logs** |
| Use a terminal anyway | Portainer → Containers → `…-devenv-1` → **Console** → User `dev`, Command `/bin/bash` → Connect |

## Versions and updates

| Tag | Use it for |
|---|---|
| `:1` | **Normal projects.** Gets every 1.x fix and improvement on *Pull and redeploy*, but never breaking changes |
| `:1.2.0` | Freezing a project on an exact build |
| `:edge` | Trying out changes to the environment itself before they're released |

To improve the environment itself (e.g. new rules for Claude), change the
`webdev-env` repo, try it on one project using `:edge`, then publish a new
GitHub release (`v1.1.0` for compatible changes, `v2.0.0` for breaking ones).
Projects on `:1` pick up `v1.1.0` the next time you click **Pull and redeploy**.
Claude's rules file is refreshed from the image on every start, so new rules
take effect straight away. Each project's own `~/.claude/CLAUDE.md` and its repo's
`CLAUDE.md` are left alone. That's where project-specific instructions go.

---

# Part C: Occasional maintenance (server shell, rarely needed)

## Network isolation (how it works)

`devenv` and `buildkit` have no network of their own. They share
`netguard`'s network namespace, and netguard is the only container with
`NET_ADMIN`. On start, it adds this firewall to that namespace:

- **Allowed:** loopback (Docker DNS, devenv ↔ buildkit), replies to inbound
  connections (SSH, dev servers), each `LAN_ALLOW` entry, and the public internet.
- **Rejected:** all private and internal ranges: `10/8`, `172.16/12`,
  `192.168/16`, `100.64/10` (CGNAT/Tailscale), `169.254/16`, multicast and
  reserved, plus IPv6 ULA/link-local. That covers your LAN, the Docker host,
  Portainer, Emby, the NAS and other containers.
- **Fail-closed:** if any rule fails, or the self-test can still reach the
  host's Portainer port, netguard exits. devenv and buildkit won't start
  without a healthy netguard.

Root inside devenv (via sudo) can't change any of this. The container has no
`NET_ADMIN` or `NET_RAW`. Docker `RUN` build steps are blocked the same way,
because BuildKit shares the namespace.

**Allowing something:** set `LAN_ALLOW` in the stack to exact entries, e.g.
`192.168.4.92:8100,192.168.4.60:5432` (append `/udp` for UDP), then
**Update the stack**. Claude can see the list and is told to ask you instead
of trying anything else. To also block reaching port-forwarded services
through your router's public IP, put that IP in `EGRESS_BLOCK_EXTRA`
(e.g. `203.0.113.7/32`).

**Check it** (internet should succeed, Portainer on the host should be refused):

```bash
C=<project>-dev-devenv-1 && docker exec $C curl -sS -m 8 -o /dev/null -w 'internet: HTTP %{http_code}\n' https://api.github.com && (docker exec $C bash -c 'timeout 5 bash -c "exec 3<>/dev/tcp/192.168.4.92/9443"' && echo 'LAN: REACHABLE - check netguard logs' || echo 'LAN: blocked (good)')
```

---

## Backups and restores

**Dev environment.** The dev container runs `devenv-backup` daily at
`BACKUP_HOUR` (default 03:00). It writes `<PROJECT_NAME>-<timestamp>.tar.gz` to
`BACKUP_TARGET` and keeps the newest `BACKUP_KEEP` (default 7). Each archive
holds:
- the Claude login and chat history
- `~/.devenv`, plus git, gh and docker config and `~/.ssh`
- all of `/workspace`, without `node_modules`, `.venv`, `dist` and caches

Toolchains and the Claude binary are left out because they reinstall
themselves.

Set `BACKUP_TARGET=/srv/devenv/backups` so backups live in a plain folder on
the Ubuntu machine. They then survive deleting a project's stack and volumes.
All projects share the folder, and each archive is prefixed with its
`PROJECT_NAME`. Create it once, owned by root and private:

```bash
sudo mkdir -p /srv/devenv/backups && sudo chown root:root /srv/devenv /srv/devenv/backups && sudo chmod 755 /srv/devenv && sudo chmod 700 /srv/devenv/backups && ls -ld /srv/devenv/backups
```

To look inside: `sudo ls -lh /srv/devenv/backups`.

**Archives contain your Claude login** (mode 600), so keep the target
private. Run a backup now, then list them:

```bash
C=<project>-dev-devenv-1 && docker exec $C /usr/local/bin/devenv-backup && docker exec $C ls -lh /backups
```

**Restore** (e.g. into a freshly created stack). This pauses Claude, unpacks
the newest archive, fixes ownership, and resumes:

```bash
C=<project>-dev-devenv-1 && docker exec -u dev $C bash -lc 'devenv claude stop' && docker exec $C bash -c 'f=$(ls -1t /backups/*.tar.gz | head -1) && echo "restoring $f" && tar -xzf "$f" -C / && chown -R dev:dev /home/dev /workspace && chown -R root:root /home/dev/.devenv/sshd' && docker exec -u dev $C bash -lc 'devenv claude start'
```

**Released app.** Before running migrations, the app copies each SQLite
database to `/data/backups/<db>-<timestamp>.sqlite3` (`BACKUP_ON_START`,
`BACKUP_KEEP`), and refuses to start if that backup fails. To undo a bad
migration, stop the stack in Portainer, then run this on the server. It uses
the newest backup; replace `<project>_data` with the release stack's
data volume name:

```bash
V=<project>_data && docker run --rm -v $V:/data alpine sh -c 'b=$(ls -1t /data/backups/db-*.sqlite3 | head -1) && echo "restoring $b" && cp "$b" /data/db.sqlite3 && rm -f /data/db.sqlite3-wal /data/db.sqlite3-shm'
```

Then run *Promote release* with the matching older version, and start the stack.

---

## Resource limits

The stacks cap CPU and memory so builds or test runs can't starve Emby and
the other services on the server:

| Variable | Default | Applies to |
|---|---|---|
| `DEVENV_MEM_LIMIT` / `DEVENV_CPUS` | 6g / 2 | dev container (Claude, dev servers, tests) |
| `BUILDKIT_MEM_LIMIT` / `BUILDKIT_CPUS` | 4g / 2 | image builds |
| `APP_MEM_LIMIT` / `APP_CPUS` | 2g / 2 | released app (raise it if Chromium PDF export needs more) |

See what the server has and what the stack is using:

```bash
echo "CPUs: $(nproc)  RAM: $(free -h | awk '/Mem:/ {print $2}')" && docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' | grep -E 'NAME|-dev-|<project>'
```

If dev servers or builds die with exit 137 / "Killed", raise the memory limit
and update the stack.

---

## How Claude is told to behave

`~/.claude/devenv-rules.md` ships in the image and is refreshed on every start.
It's imported from `~/.claude/CLAUDE.md`, which is seeded once and then belongs
to you. The rules cover:
- **Network**: no internal network. Use only `LAN_ALLOW` entries, never
  probe or tunnel around the block, and ask you when a service is missing.
- **Persistence**: only `/home/dev` and `/workspace` survive. Toolchains go
  through `mise`, system packages through `devenv apt-add`, root-level setup
  through `~/.devenv/root-setup.sh`.
- **Local tools first**: check the architecture and the container's limits,
  prefer Linux tools that work offline, and use hosted services only as a
  stated fallback.
- **Working style**: chat only. Claude never asks you to run commands, gives UI
  steps when it needs you, works in batches, and pushes or releases only when
  you say so.
- **GitHub**: commit locally to `main`, push only when asked, never commit
  secrets, and report missing token permissions. Repos in `GH_READ_TOKENS`
  are reference-only: cloned under `/workspace/_ref/`, never changed, and
  their code isn't copied in without your OK.
- **Evaluating releases**: the app shows its version, each release gets a
  plain-language changelog, Claude sends you the `APP_URL` link, and it checks
  the new version came up when it's allowed to reach it.
- **Dev servers**: bind to `0.0.0.0` on container ports 8000–8009, and give
  you links using `$DEV_HOST` and this project's host port block (`DEV_PORTS_HOST`).
- **Project-specific instructions** go in the project repo's `CLAUDE.md`,
  so the environment's rules stay generic across projects.
- **Re-creatable from the repo**: toolchains, packages, bootstrap, handover
  notes and stack settings all live in the repo. Claude archives on request
  (pushes everything until `devenv archive-check` says SAFE), and reads the
  handover notes when it starts in a fresh environment.
- **Release = one image + one single-service stack file**: web, scheduler and
  background work run in one container (no Caddy, Redis, ofelia or docker.sock).
  SQLite and media live on `/data` with a pre-migration backup, settings come
  from env vars, and the image tag is pinned in `deploy/portainer-stack.yml`
  (never `build:`).
- **Release path**: publish the image (local BuildKit with `REGISTRY_TOKEN`,
  otherwise the Actions template), then bump the stack file and tag. Then hand
  wait for you to say "release X.Y.Z". Claude then runs *Promote release*,
  after a permission prompt you tap to allow. It never pushes to `release` directly.

## Security notes

- **What the agent can do:** sudo inside an unprivileged container, its
  own project repo (fine-grained token), and the public internet.
- **What it can't do:** reach your LAN or the Docker host, change the
  firewall, use the host `docker.sock`, run privileged containers, or deploy
  without your say-so and a tap on the permission prompt.
- **BuildKit:** it runs rootless, but needs `seccomp=unconfined` and its own
  AppArmor profile (`devenv-buildkit`, which only adds permission to create user
  namespaces) to create build sandboxes. It's firewalled like
  devenv and listens only on loopback. Remove it to build only in CI.
- **Secrets:** they're stored in Portainer's stack env, so Portainer admins can
  read them. In the container they exist only in the environment and
  `/run/devenv/env` (tmpfs, mode 600), never on a volume.
- **Remote Control** keeps the session transcript on Anthropic's servers while
  connected. Execution stays on your server.
- **Permission mode:** `acceptEdits` by default. Shell commands still ask, with
  the prompts forwarded to your phone.

## Troubleshooting

| Symptom | Fix |
|---|---|
| devenv/buildkit stuck "waiting" | `docker logs <project>-dev-netguard-1`. A `FATAL` line names the bad `LAN_ALLOW` entry or the failed rule |
| `devenv login` says "claude: not found", or the install fails with `EACCES ... mkdir /home/dev/.local/share` | Older images left `~/.local` owned by root. Current images repair it on start. To fix it now, in the console run `sudo chown -R dev:dev ~/.local && curl -fsSL https://claude.ai/install.sh \| bash`, then `devenv login` |
| Chat says Claude isn't signed in | Portainer console → `devenv login` (Part A, step 4) |
| "Remote Control requires claude.ai subscription auth" | Remove `ANTHROPIC_API_KEY` / `CLAUDE_CODE_OAUTH_TOKEN` from the stack, update it, `devenv login` |
| Session missing from the app after a redeploy | Portainer → restart `…-devenv-1`; if it's still missing, Portainer console → `devenv attach` → `/remote-control` |
| "Remote Control isn't enabled for this account" | `claude auth logout && claude auth login`; on Team/Enterprise, ask an Owner |
| Claude can't reach an internal service | Intended. Add the exact `ip:port` to `LAN_ALLOW` and update the stack |
| Tool missing after a redeploy | It was installed outside the volumes. Reinstall via `mise` or `devenv apt-add` |
| `git push` 403 | Token expired or missing a permission. Update `GH_TOKEN` and update the stack |
| `devenv status` says no builder | Check `buildkit` is running, then `devenv init` |
| Exit 137 / "Killed" | Raise `DEVENV_MEM_LIMIT` or `BUILDKIT_MEM_LIMIT` (*Resource limits*, Part C) |

---

## File map

```
webdev-env/
    Dockerfile                                  image definition (also used by netguard)
    docker-compose.yml                          Portainer stack: netguard + devenv + buildkit
    stack.env.example                           env vars to paste into Portainer
    .dockerignore
    README.md                                   this guide
    .github/workflows/publish.yml               builds ghcr.io/<you>/webdev-env
    rootfs/
        etc/profile.d/devenv.sh                 PATH + env snapshot for login shells
        etc/ssh/sshd_config.d/devenv.conf       key-only SSH on 2222, persisted host keys
        etc/tmux.conf
        etc/claude-code/managed-settings.json   always ask before deploy commands
        usr/local/bin/devenv-entrypoint         root start-up: apt manifest, sshd, bootstrap, backup timer
        usr/local/bin/devenv                    helper CLI (init, login, attach, status, ...)
        usr/local/bin/devenv-claude-loop        always-on Claude with --continue + Remote Control
        usr/local/bin/devenv-backup             daily archive of login, chats, state and repos
        usr/local/bin/devenv-netguard           egress firewall (LAN block + LAN_ALLOW)
        usr/local/bin/devenv-git-credential     picks a GH_READ_TOKENS token per repo for git
        usr/local/share/devenv/claude-rules.md  Claude's standing instructions
        usr/local/share/devenv/templates/portainer-stack.yml  single-service release stack
        usr/local/share/devenv/templates/promote-release.yml  approval-gated deploy workflow
        usr/local/share/devenv/templates/release-image.yml    GitHub Actions image build (fallback)
        usr/local/share/devenv/templates/sqlite-backup.py     pre-migration SQLite backup

Persisted in the home volume (created at run time):
    ~/.devenv/apt-packages.txt   ~/.devenv/root-setup.sh   ~/.devenv/on-start.sh
    ~/.devenv/sshd/              ~/.claude/CLAUDE.md       ~/.claude/devenv-rules.md
    ~/.devenv/bootstrap.log

Kept in each project repo (maintained by Claude):
    mise.toml   .devenv/apt-packages.txt   .devenv/setup.sh   .devenv/stack.env
    CLAUDE.md   docs/HANDOVER.md           deploy/portainer-stack.yml   deploy/stack.env.example
```
