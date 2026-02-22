# Homelab bootstrap (Debian + Podman)

## What it deploys
- Jellyfin (video)
- Navidrome (music)
- Audiobookshelf (audiobooks + podcasts)
- Nextcloud (files + sharing)
- Immich (photos)

## Requirements
- Debian 13
- Disks mounted:
  - SSD mounted at `/srv` (recommended)
  - HDD mounted at `/srv/media` (recommended)

## Quick start
```bash
git clone <your repo url> homelab
cd homelab
sudo ./bootstrap.sh