# syntax=docker/dockerfile:1.7
FROM alpine:3.20

LABEL maintainer="BusterNodes / Azmal"
LABEL version="1.0"
LABEL description="BusterNodes Proxmox VE 9.3 nested QEMU appliance"

WORKDIR /vm

RUN apk add --no-cache \
    qemu-system-x86_64 \
    qemu-img \
    bash \
    curl \
    ca-certificates \
    novnc \
    websockify \
    supervisor \
    xorriso \
    tigervnc

# Proxmox VE 9.3 is based on Debian 13 (Trixie).
# The first VM boot runs cloud-init, which installs Proxmox VE automatically.
ENV RAM=8192 \
    CPU=4 \
    DISK=80 \
    VNC_PASS=admin \
    ROOT_PASS=admin \
    PVE_VERSION=9.3

RUN curl -fL --retry 5 --retry-delay 3 \
    -o /vm/debian.qcow2 \
    https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2

RUN <<'EOF'
cat > /start.sh <<'SCRIPT'
#!/bin/bash
set -euo pipefail

echo "=================================================="
echo "          BusterNodes x Azmal"
echo "       Proxmox VE ${PVE_VERSION} Appliance"
echo "=================================================="
echo "Web UI : https://<HOST-IP>:8006"
echo "Login  : root@pam"
echo "Password: [configured via ROOT_PASS]"
echo "SSH    : ssh root@<HOST-IP> -p 2222"
echo "VNC    : http://<HOST-IP>:6080/vnc.html"
echo "RAM    : ${RAM} MB | CPU: ${CPU} | Disk: ${DISK} GB"
echo "NOTE   : First boot installs Proxmox automatically."
echo "=================================================="

if [ -e /dev/kvm ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
    QEMU_ACCEL=(-enable-kvm -cpu host)
    echo "[KVM] Hardware acceleration enabled."
else
    QEMU_ACCEL=(-accel tcg -cpu max)
    echo "[WARNING] /dev/kvm unavailable. Proxmox may boot slowly;"
    echo "          nested VM acceleration will not be available."
fi

if [ ! -f /vm/pve-disk.qcow2 ]; then
    echo "[DISK] Preparing Debian 13 system disk..."
    qemu-img convert -p -f qcow2 -O qcow2 /vm/debian.qcow2 /vm/pve-disk.qcow2
    qemu-img resize /vm/pve-disk.qcow2 "${DISK}G"
else
    echo "[DISK] Persistent Proxmox disk found; keeping existing data."
fi

cat > /tmp/user-data << USERDATA
#cloud-config
hostname: pve
manage_etc_hosts: true
ssh_pwauth: true
disable_root: false

users:
  - name: root
    lock_passwd: false
    shell: /bin/bash

chpasswd:
  expire: false
  users:
    - name: root
      password: ${ROOT_PASS}
      type: text

write_files:
  - path: /root/install-proxmox.sh
    permissions: '0700'
    content: |
      #!/bin/bash
      set -euxo pipefail
      export DEBIAN_FRONTEND=noninteractive

      echo "pve" > /etc/hostname
      grep -qE '(^|[[:space:]])pve([[:space:]]|$)' /etc/hosts || \
        echo "127.0.1.1 pve.local pve" >> /etc/hosts

      apt-get update
      apt-get install -y curl ca-certificates gnupg
      install -d -m 0755 /usr/share/keyrings
      curl -fsSL https://enterprise.proxmox.com/debian/proxmox-archive-keyring-trixie.gpg \
        -o /usr/share/keyrings/proxmox-archive-keyring.gpg
      chmod 0644 /usr/share/keyrings/proxmox-archive-keyring.gpg

      cat > /etc/apt/sources.list.d/proxmox.sources <<'EOF'
      Types: deb
      URIs: http://download.proxmox.com/debian/pve
      Suites: trixie
      Components: pve-no-subscription
      Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
      EOF

      apt-get update
      apt-get install -y proxmox-default-kernel
      apt-get install -y proxmox-ve postfix open-iscsi chrony
      apt-get purge -y os-prober || true
      systemctl enable --now pve-cluster
      systemctl enable --now pvedaemon
      systemctl enable --now pveproxy
      systemctl enable --now pvestatd
      echo "Proxmox VE installation completed."
      touch /var/lib/proxmox-install-complete

runcmd:
  - [ bash, -lc, "echo 'root:${ROOT_PASS}' | chpasswd" ]
  - [ bash, -lc, "sed -i 's/^#*PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config" ]
  - [ bash, -lc, "sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config" ]
  - [ bash, -lc, "systemctl restart ssh || systemctl restart sshd" ]
  - [ bash, -lc, "/root/install-proxmox.sh > /var/log/install-proxmox.log 2>&1" ]

growpart:
  mode: auto
  devices: ['/']
resize_rootfs: true
USERDATA

cat > /tmp/meta-data <<'METADATA'
instance-id: busternodes-proxmox
local-hostname: pve
METADATA

xorriso -as mkisofs \
    -output /vm/seed.iso \
    -volid cidata \
    -joliet -rock \
    /tmp/user-data /tmp/meta-data 2>/dev/null

mkdir -p /root/.vnc
echo "${VNC_PASS}" | vncpasswd -f > /root/.vnc/passwd
chmod 600 /root/.vnc/passwd

echo "[NETWORK] QEMU user-mode networking enabled."
echo "[NETWORK] Host port 8006 -> Proxmox guest port 8006."
echo "[NETWORK] Host port 2222 -> guest SSH port 22."

exec qemu-system-x86_64 \
  "${QEMU_ACCEL[@]}" \
  -m "${RAM}" \
  -smp "${CPU},cores=${CPU},threads=1,sockets=1" \
  -machine type=q35 \
  -drive file=/vm/pve-disk.qcow2,if=virtio,format=qcow2,cache=writeback,aio=threads,discard=unmap \
  -drive file=/vm/seed.iso,if=virtio,media=cdrom,readonly=on \
  -netdev user,id=net0,hostfwd=tcp::8006-:8006,hostfwd=tcp::2222-:22 \
  -device virtio-net-pci,netdev=net0 \
  -vnc 0.0.0.0:0,password-secret=vncsec \
  -object secret,id=vncsec,data="${VNC_PASS}" \
  -smbios type=0,vendor="BusterNodes / Azmal",version="${PVE_VERSION}" \
  -smbios type=1,manufacturer="BusterNodes",product="Azmal Proxmox Appliance",version="${PVE_VERSION}",family="BusterNodes" \
  -smbios type=2,manufacturer="BusterNodes",product="Azmal" \
  -smbios type=3,manufacturer="BusterNodes" \
  -device virtio-balloon-pci \
  -device virtio-rng-pci \
  -rtc base=utc,clock=host \
  -serial mon:stdio \
  -boot order=c \
  -name "BusterNodes-Azmal-Proxmox"
SCRIPT
EOF

RUN chmod +x /start.sh

RUN <<'EOF'
cat > /etc/supervisord.conf <<'SUPERVISOR'
[supervisord]
nodaemon=true
user=root
logfile=/dev/stdout
logfile_maxbytes=0
loglevel=info

[program:novnc]
command=websockify --web=/usr/share/novnc/ 6080 localhost:5900
autostart=true
autorestart=true
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
stderr_logfile=/dev/stderr
stderr_logfile_maxbytes=0
priority=100

[program:qemu]
command=/bin/bash /start.sh
autostart=true
autorestart=false
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
stderr_logfile=/dev/stderr
stderr_logfile_maxbytes=0
priority=200
stopasgroup=true
killasgroup=true
SUPERVISOR
EOF

EXPOSE 8006 6080 2222

CMD ["/usr/bin/supervisord", "-c", "/etc/supervisord.conf"]
