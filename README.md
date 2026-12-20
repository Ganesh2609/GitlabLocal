# GitLab Local Lab

This repository runs GitLab Community Edition and GitLab Runner through Docker Compose on a local Docker Engine, including Rancher Desktop's Docker engine. ngrok provides the HTTPS address used by GitLab and the runner.

The repository keeps GitLab and Runner in separate Compose projects. GitLab data is stored in named Docker volumes so a normal stop does not remove repositories or configuration.

## Prerequisites

- Docker Desktop, Rancher Desktop, or another working Docker Engine.
- Docker Compose v2 (`docker compose`).
- ngrok installed and authenticated with `ngrok config add-authtoken ...`.
- The stable ngrok dev domain assigned to this account.

The current configured domain is `disepalous-originatively-francene.ngrok-free.dev`.

## Configuration

`.env.example` is committed and contains the supported configuration keys. Create the local configuration once:

```powershell
Copy-Item .env.example .env
```

On Unix shells:

```bash
cp .env.example .env
```

If the scripts are not executable after checkout, run `chmod +x start.sh stop.sh status.sh doctor.sh destroy.sh` once.

The local `.env` is ignored by Git. It currently contains:

- `GITLAB_EXTERNAL_URL`, the stable HTTPS ngrok address.
- `GITLAB_IMAGE`, currently `gitlab/gitlab-ce:19.7.0-ce.0`.
- `RUNNER_IMAGE`, currently `gitlab/gitlab-runner:alpine`.

Do not commit `.env`. The scripts do not store or print the runner authentication token.

## First startup and runner registration

Run the start script from any directory. It resolves paths from its own location.

Windows:

```powershell
.\start.bat
```

Unix:

```bash
./start.sh
```

The script starts ngrok on local port 80, waits for its HTTPS forwarding URL, starts GitLab, waits up to 15 minutes for local GitLab readiness, starts the Runner, and synchronizes the Runner URL when its persistent configuration already exists. The first Omnibus initialization can take several minutes.

Open the configured `GITLAB_EXTERNAL_URL` in a browser. Register the local Runner once through the GitLab UI using the group or project runner workflow. Use the URL from `.env` when GitLab asks for the instance URL. Enter the runner authentication token interactively. The token stays in the persistent `gitlab-runner-config` volume and is never written into these scripts.

After registration, verify the installation with `status.bat` or `status.sh`. On later starts, the script updates only the Runner `url` field if the configured GitLab URL changes. It preserves the token and all other Runner settings.

## Lifecycle commands

### Start

```powershell
.\start.bat
```

```bash
./start.sh
```

Start is idempotent. Existing containers and named volumes are reused. Missing containers and volumes are created by Docker Compose. The managed ngrok process is recorded in `.runtime/ngrok.pid`, and its output is written to `.runtime/ngrok.log` and `.runtime/ngrok.error.log`.

### Temporary stop

```powershell
.\stop.bat
```

```bash
./stop.sh
```

Temporary stop runs `docker compose down` for both Compose files and stops only the ngrok process started by this repository. It preserves all four named volumes and all images. It never uses `docker compose down -v`.

### Status

```powershell
.\status.bat
```

```bash
./status.sh
```

Status is read-only. It reports Docker containers, volumes, images, ngrok state, the configured and active public URL, local GitLab response, and runner configuration presence without exposing the token.

### Diagnostics

```powershell
.\doctor.bat
```

```bash
./doctor.sh
```

Doctor performs read-only checks for Docker, Compose files, ngrok, required `.env` values, common ports, and the ngrok local API.

### Permanent destroy

```powershell
.\destroy.bat
```

```bash
./destroy.sh
```

Destroy requires the exact confirmation phrase `DESTROY GITLAB LAB`. It stops both Compose projects, stops only the repository-managed ngrok session, and permanently removes these volumes:

- `gitlab-lab-config`
- `gitlab-lab-logs`
- `gitlab-lab-data`
- `gitlab-runner-config`

The script then separately asks whether to remove the configured GitLab and Runner images. It never uninstalls ngrok or removes ngrok authentication. It never runs broad Docker cleanup commands.

Deleting the local GitLab server makes it unavailable to every external runner, including a runner on another laptop. It does not delete or alter that other laptop's local runner configuration.

## Ports and architecture

- GitLab HTTP is published on local port `80`.
- GitLab SSH is published on local port `2222`.
- ngrok forwards its HTTPS endpoint to local port `80`.
- GitLab uses `nginx['listen_port'] = 80` and `nginx['listen_https'] = false` because TLS terminates at ngrok.
- GitLab data uses `gitlab-lab-config`, `gitlab-lab-logs`, and `gitlab-lab-data`.
- Runner configuration uses `gitlab-runner-config`.

The GitLab Compose file retains the current `19.7.0-ce.0` image and does not impose a Puma worker limit.

## Troubleshooting

- If Docker is unavailable, start Rancher Desktop or Docker Desktop and rerun `doctor`.
- If port 80 or 2222 is occupied, stop the conflicting service or change the Compose port mapping deliberately.
- If ngrok does not start, verify that `ngrok` is on `PATH` and authenticated.
- If the active ngrok URL differs from `.env`, stop the managed session, correct `.env`, and run `start` again.
- If GitLab is still initializing, inspect the container with `docker logs gitlab-lab` and rerun `status` later.
- If the runner is unregistered, register it once through GitLab and then rerun `status`.
- Runtime logs are in `.runtime/`. They are local-only and ignored by Git.

## Security note

An active ngrok endpoint is publicly reachable by anyone who knows or discovers its URL. Use strong GitLab credentials, avoid committing secrets, and stop the tunnel when the lab is not in use.
