Step 1 — On your local machine (Git Bash):

bash
# Update image tags in compose.yaml first, then:
# Pull new images
docker pull ghcr.io/getarcaneapp/manager:v3.1.2   # new tag
docker pull docker.io/traefik:v3.8.1               # new tag
# Save just the images to a tar
docker save ghcr.io/getarcaneapp/manager:v3.1.2 docker.io/traefik:v3.8.1 | gzip > images-upgrade.tar.gz
# Copy only the images + updated compose.yaml to remote
scp images-upgrade.tar.gz compose.yaml chetan@172.20.64.101:/home/chetan/arcane-docker-manager/

Step 2 — On the remote server:

bash
ssh chetan@172.20.64.101
cd /home/chetan/arcane-docker-manager
# Load new images into Docker cache
gzip -dc images-upgrade.tar.gz | docker load
# Restart containers with new images (data volumes untouched)
docker compose up -d