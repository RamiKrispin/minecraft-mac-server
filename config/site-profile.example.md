# Minecraft host profile

`make profile` copies this template to `site-profile.md` in your settings folder (`~/.config/minecraft-mac-server`, outside the repository). Fill in that copy, and keep machine-specific values out of this template. Keep passwords, private keys, and access tokens in their credential stores.

Keep the row labels (the first column) unchanged, because scripts may rely on them.

## Mac role

Enter `development` or `host`.

- `development`: used to build and test the setup, with disposable worlds and the server reachable only from this Mac (loopback).
- `host`: runs the server that players join. Only one live server may run a given world.

| Role field | Value |
|---|---|
| Mac role | |

## Operator inputs

You decide these.

| Operator input | Value |
|---|---|
| Expected concurrent players | |
| Hosting schedule | |
| Planned access (home LAN or home LAN plus Tailscale) | |
| Client editions and devices for testing | |
| Separate backup destination | |
| Backup frequency and retention | |

## Detected by preflight

These describe the current state of this Mac, as detected by preflight. They can change, for example after a macOS update.

`make preflight` only compares these rows with the Mac. `make profile` writes them and keeps the previous copy in `profile-backups/` in the same folder. Write a literal pipe inside a cell as `\|`.

| Detected field | Value |
|---|---|
| Mac model | |
| Chip and architecture | |
| macOS version | |
| Installed RAM | |
| Free storage | |
| Docker engine readiness | |
| Firewall state | |
| Sleep settings | |
| Tailscale installed | |
| Docker Desktop start at sign-in | |
