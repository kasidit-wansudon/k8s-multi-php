#!/bin/bash
# ═══════════════════════════════════════════════════════
#  K8s — Deploy ทั้งหมดด้วยคำสั่งเดียว
#  รองรับทั้ง Docker Desktop (Mac) และ K3s (Linux)
#  สั่ง: ./deploy.sh
# ═══════════════════════════════════════════════════════

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

echo "🚀 K8s — Starting full deploy..."
echo ""

# ─────────────────────────────────────────────────────
# STEP 0: ตรวจจับ runtime — Docker Desktop หรือ K3s
# ─────────────────────────────────────────────────────
echo "🔍 Detecting K8s runtime..."

RUNTIME=""  # "desktop" or "k3s"

# ลอง K3s ก่อน (Linux server)
if command -v k3s &>/dev/null; then
  RUNTIME="k3s"
  echo "   ✅ K3s detected"
  # ตรวจว่า K3s service ทำงานอยู่
  if ! systemctl is-active --quiet k3s 2>/dev/null; then
    echo "   ⚠️  K3s service ไม่ทำงาน — กำลังเริ่ม..."
    sudo systemctl start k3s
    sleep 5
  fi
  # ตั้ง KUBECONFIG ให้ kubectl ใช้ได้
  export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
  # ถ้า kubectl ไม่มี ใช้ k3s kubectl แทน
  if ! command -v kubectl &>/dev/null; then
    alias kubectl='k3s kubectl'
    KUBECTL="k3s kubectl"
  else
    KUBECTL="kubectl"
  fi
else
  # ลอง Docker Desktop K8s (Mac/Windows)
  NODES=$(docker ps --format "{{.Names}}" | grep -E "^desktop-(control-plane|worker)" || true)
  if [ -n "$NODES" ]; then
    RUNTIME="desktop"
    KUBECTL="kubectl"
    echo "   ✅ Docker Desktop K8s detected"
    echo "   Found nodes:"
    for NODE in $NODES; do echo "   - $NODE"; done
  fi
fi

if [ -z "$RUNTIME" ]; then
  echo "❌ ไม่พบ K8s runtime — ติดตั้ง K3s ก่อน:"
  echo "   curl -sfL https://get.k3s.io | sh -"
  echo "   หรือเปิด Docker Desktop แล้ว enable Kubernetes"
  exit 1
fi

echo ""

# ─────────────────────────────────────────────────────
# STEP 1: ติดตั้ง PHP Frameworks (ถ้ายังไม่ได้ติดตั้ง)
# ─────────────────────────────────────────────────────
echo "📦 Checking PHP frameworks..."

# โค้ดของแอปอยู่ใน repo แล้ว ขาดแค่ vendor/ — platform reqs ถูกตรวจใน image จริง
install_vendor() {
  local app="$1" name="$2"
  if [ -f "$SCRIPT_DIR/apps/$app/vendor/autoload.php" ]; then
    echo "   ✅ $name — already installed (skipping)"
    return
  fi
  echo "   ⏳ Installing $name dependencies..."
  docker run --rm -v "$SCRIPT_DIR/apps/$app":/app -u "$(id -u):$(id -g)" \
    composer:2 install --no-interaction --no-scripts $3
  echo "   ✅ $name installed"
}
install_vendor zend2   "Laminas MVC" "--ignore-platform-req=php --ignore-platform-req=ext-intl"
install_vendor laravel "Laravel" ""

# Laravel ต้องมี APP_KEY (ค่า DB มาจาก ConfigMap/Secret)
if [ ! -f "$SCRIPT_DIR/apps/laravel/.env" ]; then
  sed "s|^APP_KEY=.*|APP_KEY=base64:$(openssl rand -base64 32)|" \
    "$SCRIPT_DIR/apps/laravel/.env.example" > "$SCRIPT_DIR/apps/laravel/.env"
  echo "   ✅ .env created with a new APP_KEY"
fi

# Set permissions for Laravel
echo "   🔒 Setting Laravel permissions..."
chmod -R 777 "$SCRIPT_DIR/apps/laravel/storage" \
             "$SCRIPT_DIR/apps/laravel/bootstrap/cache" \
             "$SCRIPT_DIR/apps/laravel/database"
echo "   ✅ Permissions set"
echo ""

# ─────────────────────────────────────────────────────
# STEP 2: Build custom PHP images
# ─────────────────────────────────────────────────────
echo "🐳 Building custom PHP images..."

if ! docker image inspect lab-php83:latest &>/dev/null; then
  echo "   ⏳ Building lab-php83 (PHP 8.3-FPM + Redis สำหรับ Laminas)..."
  docker build -f "$SCRIPT_DIR/docker/php83.Dockerfile" \
    -t lab-php83:latest "$SCRIPT_DIR/docker"
  echo "   ✅ lab-php83 built"
else
  echo "   ✅ lab-php83 — already built (skipping)"
fi

if ! docker image inspect lab-php84:latest &>/dev/null; then
  echo "   ⏳ Building lab-php84 (PHP 8.4-FPM + Redis สำหรับ Laravel)..."
  docker build -f "$SCRIPT_DIR/docker/php84.Dockerfile" \
    -t lab-php84:latest "$SCRIPT_DIR/docker"
  echo "   ✅ lab-php84 built"
else
  echo "   ✅ lab-php84 — already built (skipping)"
fi
echo ""

# ─────────────────────────────────────────────────────
# STEP 3: Load images เข้า K8s
# ─────────────────────────────────────────────────────
echo "📦 Loading images into K8s..."

IMAGES=(
  "lab-php83:latest"
  "lab-php84:latest"
  "phpmyadmin:latest"
  "mariadb:10.11"
  "httpd:2.4"
  "redis:7.2-alpine"
)

for IMAGE in "${IMAGES[@]}"; do
  if ! docker image inspect "$IMAGE" &>/dev/null; then
    echo "   ⬇️  Pulling $IMAGE..."
    docker pull "$IMAGE"
  fi

  if [ "$RUNTIME" = "k3s" ]; then
    # K3s: save จาก Docker แล้ว import เข้า K3s containerd
    echo "   ⏳ $IMAGE → K3s containerd"
    docker save "$IMAGE" | sudo k3s ctr images import - &>/dev/null
    echo "   ✅ $IMAGE done"
  else
    # Docker Desktop: load เข้าทุก node
    for NODE in $NODES; do
      echo "   ⏳ $IMAGE → $NODE"
      docker save "$IMAGE" | docker exec -i "$NODE" ctr -n k8s.io images import - &>/dev/null
    done
    echo "   ✅ $IMAGE done"
  fi
done
echo ""

# ─────────────────────────────────────────────────────
# STEP 4: เตรียม app code สำหรับ hostPath
# ─────────────────────────────────────────────────────
echo "📁 Preparing app code for K8s..."

if [ "$RUNTIME" = "k3s" ]; then
  # K3s: host filesystem = K8s node filesystem โดยตรง
  # สร้าง /apps/ symlink หรือ copy ไว้ที่ /apps/
  APPS_DIR="/apps"
  sudo mkdir -p "$APPS_DIR/zend2" "$APPS_DIR/laravel"
  sudo rsync -a --delete "$SCRIPT_DIR/apps/zend2/" "$APPS_DIR/zend2/"
  sudo rsync -a --delete "$SCRIPT_DIR/apps/laravel/" "$APPS_DIR/laravel/"
  sudo chmod -R 777 "$APPS_DIR/laravel/storage" \
                     "$APPS_DIR/laravel/bootstrap/cache" \
                     "$APPS_DIR/laravel/database" || true
  echo "   ✅ App code synced to $APPS_DIR"
else
  # Docker Desktop: copy เข้า node containers
  for NODE in $NODES; do
    docker exec "$NODE" mkdir -p /apps/zend2 /apps/laravel
    docker cp "$SCRIPT_DIR/apps/zend2/."  "$NODE:/apps/zend2/"
    docker cp "$SCRIPT_DIR/apps/laravel/." "$NODE:/apps/laravel/"
    docker exec "$NODE" chmod -R 777 /apps/laravel/storage \
                                      /apps/laravel/bootstrap/cache \
                                      /apps/laravel/database || true
    echo "   ✅ $NODE — apps synced"
  done
fi
echo ""

# ─────────────────────────────────────────────────────
# STEP 5: แทนค่า hostPath จริงใน YAML ชั่วคราว
# ─────────────────────────────────────────────────────
TMPDIR_YAML=$(mktemp -d)
for f in "$SCRIPT_DIR"/base/*.yaml; do
  sed 's|/HOST_APPS/|/apps/|g' "$f" > "$TMPDIR_YAML/$(basename "$f")"
done

# ─────────────────────────────────────────────────────
# STEP 6: TLS cert
#   Mac: mkcert (browser เชื่อถือได้)
#   Linux: openssl self-signed (สำหรับ dev/lab)
# ─────────────────────────────────────────────────────
echo "🔐 Setting up TLS certificate..."

CERT_DIR="$SCRIPT_DIR/certs"
mkdir -p "$CERT_DIR"

if [ ! -f "$CERT_DIR/lab-tls.crt" ] || [ ! -f "$CERT_DIR/lab-tls.key" ]; then
  if command -v mkcert &>/dev/null; then
    echo "   ⏳ Generating mkcert certificate..."
    mkcert -key-file "$CERT_DIR/lab-tls.key" \
           -cert-file "$CERT_DIR/lab-tls.crt" \
           zend2.localhost laravel.localhost localhost "*.localhost"
    echo "   ✅ Certificate generated (mkcert — trusted by browser)"
  else
    echo "   ⏳ Generating self-signed certificate (openssl)..."
    openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
      -keyout "$CERT_DIR/lab-tls.key" \
      -out "$CERT_DIR/lab-tls.crt" \
      -subj "/CN=localhost" \
      -addext "subjectAltName=DNS:zend2.localhost,DNS:laravel.localhost,DNS:localhost,DNS:*.localhost" \
      2>/dev/null
    echo "   ✅ Self-signed certificate generated (browser จะขึ้น warning — ปกติสำหรับ dev)"
  fi
else
  echo "   ✅ Using existing cert: $CERT_DIR/lab-tls.crt"
fi
echo ""

# ─────────────────────────────────────────────────────
# STEP 7: Deploy resources ตามลำดับ
# ─────────────────────────────────────────────────────
echo "📋 Applying Kubernetes resources..."

$KUBECTL apply -f "$TMPDIR_YAML/namespace.yaml"

$KUBECTL create secret tls lab-tls \
  --cert="$CERT_DIR/lab-tls.crt" \
  --key="$CERT_DIR/lab-tls.key" \
  -n lab --dry-run=client -o yaml | $KUBECTL apply -f -

$KUBECTL apply -f "$TMPDIR_YAML/mysql-secret.yaml"
$KUBECTL apply -f "$SCRIPT_DIR/base/app-env-configmap.yaml"
$KUBECTL apply -f "$TMPDIR_YAML/mysql-init-configmap.yaml"
$KUBECTL apply -f "$TMPDIR_YAML/app-code-configmap.yaml"
$KUBECTL apply -f "$TMPDIR_YAML/apache-config.yaml"
$KUBECTL apply -f "$TMPDIR_YAML/mysql.yaml"
$KUBECTL apply -f "$TMPDIR_YAML/phpmyadmin.yaml"
$KUBECTL apply -f "$TMPDIR_YAML/php74.yaml"
$KUBECTL apply -f "$TMPDIR_YAML/php84.yaml"
$KUBECTL apply -f "$TMPDIR_YAML/apache.yaml"
$KUBECTL apply -f "$SCRIPT_DIR/base/redis.yaml"
$KUBECTL apply -f "$SCRIPT_DIR/base/k8s-rbac.yaml"
$KUBECTL apply -f "$SCRIPT_DIR/base/hpa.yaml"

rm -rf "$TMPDIR_YAML"
echo ""

# ─────────────────────────────────────────────────────
# STEP 8: รอทุก deployment พร้อม
# ─────────────────────────────────────────────────────
echo "⏳ Waiting for all pods to be ready..."
$KUBECTL wait --for=condition=available deployment --all -n lab --timeout=180s
echo ""

# ─────────────────────────────────────────────────────
# STEP 9: Port-forward (background)
#   Linux server: bind 0.0.0.0 เพื่อให้เข้าจากภายนอกได้
# ─────────────────────────────────────────────────────
echo "🔗 Starting port-forward..."
pkill -f "kubectl port-forward svc/(apache|phpmyadmin)" 2>/dev/null || true
sleep 1

if [ "$RUNTIME" = "k3s" ]; then
  # K3s: NodePort เปิดอยู่แล้วที่ 30080, 30443, 30888
  # แต่ยังเพิ่ม port-forward ให้ phpMyAdmin ที่ 9888
  $KUBECTL port-forward --address 0.0.0.0 svc/phpmyadmin 9888:80 -n lab &>/dev/null &
  echo "   ✅ NodePort พร้อมใช้ (30080/30443/30888)"
  echo "   ✅ phpMyAdmin port-forward → 0.0.0.0:9888"
else
  $KUBECTL port-forward svc/apache     30080:80  -n lab &>/dev/null &
  $KUBECTL port-forward svc/apache     30443:443 -n lab &>/dev/null &
  $KUBECTL port-forward svc/phpmyadmin 9888:80   -n lab &>/dev/null &
  echo "   ✅ Port-forward running in background"
fi

sleep 2
echo ""

# ─────────────────────────────────────────────────────
# STEP 10: สรุปผล
# ─────────────────────────────────────────────────────

# หา IP สำหรับแสดงผล
if [ "$RUNTIME" = "k3s" ]; then
  SERVER_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
  [ -z "$SERVER_IP" ] && SERVER_IP="<your-server-ip>"
fi

echo "════════════════════════════════════════════════"
echo "  ✅ Deploy สำเร็จ!"
echo "════════════════════════════════════════════════"
echo ""
$KUBECTL get pods -n lab
echo ""

if [ "$RUNTIME" = "k3s" ]; then
  echo "  🌐 Laminas MVC   → https://$SERVER_IP:30443  (Host: zend2.localhost)"
  echo "  🚀 Laravel       → https://$SERVER_IP:30443  (Host: laravel.localhost)"
  echo "  📈 K8s Console   → https://$SERVER_IP:30443/k8s"
  echo "  📊 phpMyAdmin    → http://$SERVER_IP:30888"
  echo ""
  echo "  💡 เพิ่มใน /etc/hosts ของเครื่อง client:"
  echo "     $SERVER_IP  zend2.localhost laravel.localhost"
  echo ""
  echo "  🔒 Self-signed cert — browser จะขึ้น warning (ปกติสำหรับ dev/lab)"
else
  echo "  🌐 Laminas MVC   → https://zend2.localhost:30443"
  echo "  🚀 Laravel       → https://laravel.localhost:30443"
  echo "  📈 K8s Console   → https://laravel.localhost:30443/k8s"
  echo "  📊 phpMyAdmin    → http://localhost:9888"
  echo ""
  echo "  🔒 HTTPS พร้อมใช้ — mkcert CA ติดตั้งใน Mac แล้ว browser ไม่ขึ้น warning"
fi
echo ""
echo "  🔄 sync code ใหม่หลังแก้ไฟล์: ./sync-code.sh"
echo "  📖 Lab & Test Cases: cat lab.md"
echo "  🗑️  ลบทั้งหมด: kubectl delete namespace lab"
echo "  🔌 หยุด port-forward: pkill -f 'kubectl port-forward'"
echo ""
