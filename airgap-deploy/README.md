# Air-Gap Packaging & Remote Deployment (`airgap-deploy/`)

Package Arcane Manager & Traefik Docker images and configs on an online workstation, transfer via SSH/SCP (or USB), and deploy onto air-gapped Linux VMs.

---

## Files
* [`bundle_and_push.ps1`](bundle_and_push.ps1) — PowerShell bundler & SSH/SCP deployer.
* [`bundle_and_push.sh`](bundle_and_push.sh) — Bash bundler & SSH/SCP deployer.
* [`deploy_on_server.sh`](deploy_on_server.sh) — Server-side offline image loader & stack launcher.

---

## Usage Examples

### 1. Full Bundle & Deploy (Images + Configs + Start)
```powershell
.\airgap-deploy\bundle_and_push.ps1 -Target "ubuntu@192.168.1.100" -Dest "/opt/arcane-docker-manager" -AutoRun
```
```bash
./airgap-deploy/bundle_and_push.sh -t ubuntu@192.168.1.100 -d /opt/arcane-docker-manager -r
```

### 2. Upload & Load Docker Images ONLY (No Compose/Env/Restart)
```powershell
# PowerShell: save, upload, and `docker load` images only
.\airgap-deploy\bundle_and_push.ps1 -ImagesOnly -Target "ubuntu@192.168.1.100" -Dest "/opt/arcane-docker-manager" -AutoRun

# Or create docker-images.tar.gz only for USB transfer
.\airgap-deploy\bundle_and_push.ps1 -ImagesOnly -BundleOnly
```
```bash
# Bash: save, upload, and `docker load` images only
./airgap-deploy/bundle_and_push.sh --images-only -t ubuntu@192.168.1.100 -d /opt/arcane-docker-manager -r

# On the server manually:
gzip -dc docker-images.tar.gz | sudo docker load
# (or: sudo ./deploy_on_server.sh --images-only)
```

### 3. Upload & Deploy Code/Configs ONLY (Images Already Loaded on Server)
```bash
# Bash: skip pulling/saving images, transfer configs/traefik/compose only and restart
./airgap-deploy/bundle_and_push.sh --code-only -t ubuntu@192.168.1.100 -d /opt/arcane-docker-manager -r
```
```powershell
# PowerShell:
.\airgap-deploy\bundle_and_push.ps1 -CodeOnly -Target "ubuntu@192.168.1.100" -Dest "/opt/arcane-docker-manager" -AutoRun
```

### 4. True Air-Gap Full Bundle (USB / Offline)
```bash
./airgap-deploy/bundle_and_push.sh --bundle-only
```
On the offline server:
```bash
mkdir -p /opt/arcane-docker-manager
tar -xzf arcane-airgap-bundle.tar.gz -C /opt/arcane-docker-manager
cd /opt/arcane-docker-manager
chmod +x deploy_on_server.sh
sudo ./deploy_on_server.sh
```
