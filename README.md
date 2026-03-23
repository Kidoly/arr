# ARR Stack Setup Guide

## Useful links
- [Servarr Wiki](https://wiki.servarr.com/)
- [TRaSH Guides](https://trash-guides.info/)
- [ASCII Art Generator](https://patorjk.com/software/taag/#p=display&f=ANSI%20Shadow)

## Download project files
Repository:
https://github.com/Kidoly/arr

Example:

```bash
cd /home/kidoly/Downloads
unzip arr
```
## Install docker adn docker compose
```bash
# Add Docker's official GPG key:
sudo apt update
sudo apt install ca-certificates curl
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc

# Add the repository to Apt sources:
sudo tee /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/debian
Suites: $(. /etc/os-release && echo "$VERSION_CODENAME")
Components: stable
Signed-By: /etc/apt/keyrings/docker.asc
EOF

sudo apt update

sudo apt install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
```

## Start and stop the stack
Make sure you are in the folder containing `docker-compose.yaml` and `.env`, then run:

```bash
sudo docker compose up -d
```

### Required environment files
Before starting, make sure these files exist and are configured:

- `.env` (used by most services)
- `vpn/wg.env` (used by Gluetun/VPN)

Without `vpn/wg.env`, `qbittorrent` will not start because it depends on the `vpn` service.

## Permissions
Set ownership for the base media folder defined in `.env` (default: `/media/Arr`) using the UID/GID from `.env`:

```bash
chown -R 1000:1000 /media/Arr
```

## First-time service configuration

### 1) qBittorrent
qBittorrent starts with a temporary admin password.

1. Read container logs:
  ```bash
  sudo docker logs qbittorrent
  ```
2. Find the temporary password in the logs.
3. Open http://localhost:8080 and log in.
4. Go to **Tools → Options → WebUI**:
  - Change username/password.
  - Optionally enable *Bypass authentication for clients on localhost*.

### 2) Prowlarr
Open http://localhost:9696.

1. Go to **Settings → Download Clients → + → qBittorrent**.
2. Set:
  - Port: qBittorrent WebUI port (default `8080`)
  - Username/password: values set in qBittorrent
  - Host: `qbittorrent`, `localhost`, or your host IP
3. Click **Test** and save when successful.

### 3) Sonarr
Open http://localhost:8989.

1. **Settings → Media Management → Add Root Folder**
  - Use the right side of the Sonarr volume mapping.
  - Example: `${ARRPATH}Sonarr/tvshows:/data/tvshows` → root folder is `/data/tvshows`.
2. **Settings → Download Clients → + → qBittorrent** (same as in Prowlarr).
3. Copy Sonarr API key from **Settings → General**.
4. In Prowlarr, go to **Settings → Apps → + → Sonarr** and paste API key.
5. In Sonarr, enable **Show Advanced**, then set backup path under **Backups**.
  - Example: `${ARRPATH}Sonarr/backup:/data/Backup` → use `/data/Backup`.

### 4) Radarr
Open http://localhost:7878.

1. Set root folder in **Settings → Media Management** (example: `/data/movies`).
2. Configure qBittorrent in **Settings → Download Clients**.
3. Copy API key from **Settings → General**.
4. Add Radarr in Prowlarr under **Settings → Apps**.
5. Enable **Show Advanced** and set backup folder (example: `/data/Backup`).

### 5) Lidarr
Open http://localhost:8686 and repeat the same setup flow as Sonarr/Radarr.


### 6) Homarr
Open http://localhost:7575.

### 7) Jellyseerr
Open http://localhost:5055.

Use Jellyseerr as a request frontend connected to Jellyfin, Sonarr, and Radarr.

### 8) Bazarr
Open http://localhost:6767.

Configure subtitle paths to match mounted folders:
- `/data/Movies`
- `/data/TVShows`

### 9) VPN (Gluetun)
`qbittorrent` runs through the `vpn` container (`network_mode: service:vpn`).

If qBittorrent is unreachable on port `8080`, first check that the `vpn` container is healthy and your `vpn/wg.env` values are correct.

## Add indexers in Prowlarr
1. In Prowlarr, open **Indexers**.
2. Click **Add Indexer**, select an indexer, test, and save.
3. Click **Sync App Indexers**.
4. In **Settings → Apps**, verify each app shows **Full Sync**.

At this point, your ARR stack is ready. You can add movies in Radarr and series in Sonarr, then trigger searches.

## Jellyfin setup
Open http://localhost:8096.

If startup fails because port `1900` is already used (often by `rygel`), remove it and restart:

```bash
sudo apt-get remove rygel
sudo docker compose up -d
```

In Jellyfin, map libraries to the container paths from your compose volumes (the right side of each `host:container` mapping).

Example:

```yaml
volumes:
  - ${ARRPATH}Radarr/movies:/data/Movies
  - ${ARRPATH}Sonarr/tvshows:/data/TVShows
  - ${ARRPATH}Lidarr/music:/data/Music
  - ${ARRPATH}Readarr/books:/data/Books
```

Use these paths in Jellyfin:
- `/data/Movies`
- `/data/TVShows`
- `/data/Music`
- `/data/Books`