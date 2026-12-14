# deploy-workflows

Reusable GitHub Actions workflows that deploy a project when you push. Each project adds one
short workflow file that calls one of these; the build, upload and restart happen on GitHub.

| Workflow | For | Needs on the server |
| --- | --- | --- |
| [`cpanel-ssh.yml`](.github/workflows/cpanel-ssh.yml) | cPanel: Node.js (Passenger), PHP/Laravel, static sites | SSH access |
| [`cpanel-ftp.yml`](.github/workflows/cpanel-ftp.yml) | cPanel without SSH: PHP, static sites, simple Node.js apps | FTP account |
| [`docker-vps.yml`](.github/workflows/docker-vps.yml) | Any server with Docker Compose | SSH access, Docker |
| [`build-branch.yml`](.github/workflows/build-branch.yml) + [`server/pull-deploy.sh`](server/pull-deploy.sh) | Hosts GitHub cannot reach (incoming SSH blocked, FTP sub-accounts refused) | A cron job; git |

Callers refer to a version: `Raphtildai/deploy-workflows/.github/workflows/cpanel-ssh.yml@main`.
Once this settles, tag a release (`git tag v1 && git push --tags`) and use `@v1`, so a change here
cannot break every project at once.

This repository must be **public**, or private with Settings › Actions › General › Access set to
"Accessible from repositories owned by the user", for other repositories to call it.

## Adding a project

### Node.js app on cPanel (SSH)

```yaml
# .github/workflows/deploy.yml
name: Deploy
on:
  push:
    branches: [main]
jobs:
  deploy:
    uses: Raphtildai/deploy-workflows/.github/workflows/cpanel-ssh.yml@main
    with:
      build_command: npm ci && npm run build && npm prune --omit=dev
      remote_dir: apps/myapp          # cPanel "Application root"
      restart_dir: apps/myapp
      keep: |
        .env
        /tmp/
        /stderr.log
        /uploads/
      health_url: https://myapp.example.com/health
    secrets: inherit
```

This uploads your `node_modules`. If the host uses CloudLinux's "Setup Node.js App" and refuses a
`node_modules` folder in the application root, either keep `node_modules/` in `keep` and press
"Run NPM Install" there after dependency changes, or put dependencies one folder above the
application root (Node looks in parent folders). [Mizani's deploy](https://github.com/Raphtildai/inventory-management/tree/master/deploy/cpanel) does the latter.

### Laravel on cPanel (SSH)

```yaml
    uses: Raphtildai/deploy-workflows/.github/workflows/cpanel-ssh.yml@main
    with:
      php_version: "8.3"
      build_command: npm ci && npm run build      # front-end assets, if any
      remote_dir: apps/mylaravel                  # point the domain's document root at apps/mylaravel/public
      keep: |
        .env
        /storage/
        /bootstrap/cache/
        /public/storage
        node_modules/
      post_deploy_command: php artisan migrate --force && php artisan optimize
      health_url: https://mylaravel.example.com/up
    secrets: inherit
```

### Static site or React/Vite build on cPanel

```yaml
    uses: Raphtildai/deploy-workflows/.github/workflows/cpanel-ssh.yml@main
    with:
      build_command: npm ci && npm run build
      local_dir: dist
      remote_dir: mysite.example.com              # the domain's document root
      keep: |
        .htaccess
        .well-known/
```

If the build needs values kept as secrets (React's `REACT_APP_*`, Vite's `VITE_*`), put the lines of your
`.env` in one repository secret named `BUILD_ENV` and call with `secrets: inherit`: it is written to
`.env` before the build. Works with both cPanel workflows.

### No SSH: FTP

```yaml
    uses: Raphtildai/deploy-workflows/.github/workflows/cpanel-ftp.yml@main
    with:
      build_command: npm ci && npm run build
      local_dir: dist
      remote_dir: mysite.example.com/
    secrets: inherit                              # FTP_SERVER, FTP_USERNAME, FTP_PASSWORD
```

Use this route when the host blocks incoming SSH from GitHub's
runners (the SSH workflow then fails at "Set up SSH").

### Docker on a VPS

```yaml
    permissions:
      contents: read
      packages: write
    uses: Raphtildai/deploy-workflows/.github/workflows/docker-vps.yml@main
    with:
      images: '[{"name":"myapp","dockerfile":"Dockerfile"}]'
      remote_dir: /srv/myapp                      # holds docker-compose.yml and .env
      health_url: https://myapp.example.com/health
    secrets: inherit                              # VPS_HOST, VPS_USER, VPS_SSH_KEY, VPS_KNOWN_HOSTS
```

The server's compose file uses `image: ghcr.io/<owner>/myapp:${TAG:-latest}`. If the package is
private, sign the server in once: `docker login ghcr.io` with a token that has `read:packages`.

## Pull deploy (the host cannot be reached from GitHub)

GitHub builds the project and publishes the result to a `deploy` branch of the same repository.
A cron job on the server runs [`server/pull-deploy.sh`](server/pull-deploy.sh), which fetches that
branch for every site it knows and updates the site's folder when there is a new build. No server
login is stored in GitHub; the server holds one read-only GitHub token.

### Per project

```yaml
# .github/workflows/deploy.yml
name: Deploy
on:
  push:
    branches: [master]
  workflow_dispatch:
jobs:
  deploy:
    permissions:
      contents: write                             # to push the deploy branch
    uses: Raphtildai/deploy-workflows/.github/workflows/build-branch.yml@main
    with:
      build_command: npm ci && npm run build
      local_dir: build                            # or dist
    secrets: inherit                              # BUILD_ENV, if the build needs .env values
```

Then add one line to `~/.pull-deploy/sites` on the server (and the repository to the token, if
it is private):

```
OWNER/REPO  deploy  path/to/document-root  [command run after each update]
```

Build-time values (`REACT_APP_*`, `VITE_*`) go in the repository secret `BUILD_ENV`, as `.env` lines.
Runtime values of a server app stay in its `.env` on the server, which an update never touches.

### Once per server (cPanel › Terminal)

```sh
mkdir -p ~/.pull-deploy && chmod 700 ~/.pull-deploy
curl -fsSL https://raw.githubusercontent.com/Raphtildai/deploy-workflows/main/server/pull-deploy.sh -o ~/.pull-deploy/pull-deploy.sh
chmod 700 ~/.pull-deploy/pull-deploy.sh
# Private repositories: a fine-grained token (github.com › Settings › Developer settings),
# "Only select repositories", permission Contents: Read-only.
# Paste it into the file on its own (not as part of a block of commands), then Ctrl+O, Enter, Ctrl+X:
nano ~/.pull-deploy/token
chmod 600 ~/.pull-deploy/token
# Should print 200 (401: wrong token; 404: the token cannot see that repository):
curl -s -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $(tr -d '[:space:]' < ~/.pull-deploy/token)" https://api.github.com/repos/OWNER/REPO
```

Add the cron job (cPanel › Cron Jobs, every 5 minutes):

```
*/5 * * * * $HOME/.pull-deploy/pull-deploy.sh
```

Run `~/.pull-deploy/pull-deploy.sh; tail ~/.pull-deploy/log` to deploy straight away and see the result.
Updating the script later is the same `curl` line.

### When the account runs out of processes

Shared hosts limit how many processes (and threads) an account may run; when they are used up,
even cPanel's Terminal will not open. [`server/rescue.sh`](server/rescue.sh) is a watchdog that
works without a terminal. Install it from cPanel's web pages:

1. File Manager › home folder › **+ File** `rescue.sh` › Edit › paste the contents of
   [`server/rescue.sh`](server/rescue.sh) › Save.
2. Cron Jobs › Once Per Minute › command `bash $HOME/rescue.sh >/dev/null 2>&1`.

Every minute it ends deploy and git processes stuck for over 10 minutes, and when the account is
busy it saves the list of processes to `~/rescue-snapshots.txt` (what uses them). To stop
everything the account runs, create an empty file named `RESCUE` in the home folder with File
Manager: within a minute all processes are stopped, the list is saved first, and the file is
removed. Node apps under Passenger start again on their next visit. The log is
`~/rescue-log.txt`.

An update writes the files of the new build, removes files the previous build had and the new one
does not, and leaves everything else in the folder alone (`.well-known/`, `.env`, uploads). Targets
outside the home folder, the home folder itself and `public_html` itself are refused.

## Secrets

Set these once per repository (Settings › Secrets and variables › Actions), or once for all
repositories as organization secrets.

**cPanel over SSH**

```sh
ssh-keygen -t ed25519 -N "" -C "github-deploy" -f deploy-key
ssh-keyscan -p PORT HOST > known-hosts
```

In cPanel › SSH Access › Manage SSH Keys, import `deploy-key.pub` and click **Authorize**. Then:

```sh
gh secret set CPANEL_HOST --body "HOST"
gh secret set CPANEL_USER --body "CPANEL_ACCOUNT"
gh secret set CPANEL_SSH_PORT --body "PORT"          # optional, default 22
gh secret set CPANEL_SSH_KEY < deploy-key
gh secret set CPANEL_KNOWN_HOSTS < known-hosts
rm deploy-key deploy-key.pub known-hosts
```

`CPANEL_KNOWN_HOSTS` pins the server's identity, so a deploy cannot be redirected to another
machine. If the host changes its SSH keys, run `ssh-keyscan` again and update the secret.

The same key can serve every project on one cPanel account.

## Safety rails

- Uploads use `rsync --delete`: files on the server that are not in the build are removed,
  except paths listed in `keep`. Put everything the server writes (uploads, logs, `.env`) in `keep`.
- Deploying into the home folder or `public_html` itself is refused; give each app its own folder.
- One deploy per project and environment runs at a time; a newer one waits.
- A failed health check marks the run red, so you see it in GitHub and get an email.
- Each workflow uses a GitHub environment (`production` by default). Add a required reviewer to it
  under Settings › Environments if you want to approve deploys by hand.
