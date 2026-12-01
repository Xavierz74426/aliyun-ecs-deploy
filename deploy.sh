#!/usr/bin/env bash
# ============================================================================
# 一键部署：A股预测平台（8003）+ 自动获客工作台（8002）
# 目标机器：阿里云 ECS，Ubuntu 22.04，2核 2G（ecs.e-c1m1.large）
#
# 用法：
#   1. 把本脚本 + 两个 tar.gz 传到服务器同一个目录，例如 /root/deploy/
#        scp deploy.sh ashare-predict-20261201.tar.gz \
#            lead-gen-platform-20261201.tar.gz root@<服务器公网IP>:/root/deploy/
#   2. 以 root 登录服务器，运行：
#        cd /root/deploy && bash deploy.sh
#
# 脚本可重复运行：已下载的 Kronos 权重、已建好的 venv 不会重复下载安装；
# .env 和 systemd 服务文件每次都会重写。
#
# 注意：本脚本只做本机部署，不连任何外部服务器；不写任何真实密钥。
# ============================================================================
set -euo pipefail

# ---------- 0. 基本检查 ----------
if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: 请以 root 身份运行本脚本（sudo -i 后再跑）。"
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ASHARE_TGZ="$SCRIPT_DIR/ashare-predict-20261201.tar.gz"
LEADGEN_TGZ="$SCRIPT_DIR/lead-gen-platform-20261201.tar.gz"
for f in "$ASHARE_TGZ" "$LEADGEN_TGZ"; do
  [ -f "$f" ] || { echo "ERROR: 找不到 $f，请把两个 tar.gz 和本脚本放在同一目录。"; exit 1; }
done

echo "=== 部署开始：$(date '+%F %T %Z') ==="

# ---------- 1. 系统依赖 + Python 3.12 ----------
echo "--- [1/9] 安装系统依赖与 Python 3.12 ---"
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y software-properties-common git curl wget unzip \
  ufw sqlite3 htop build-essential ca-certificates lsb-release

# Ubuntu 22.04 默认仓库只有 Python 3.10，用 deadsnakes PPA 装 3.12
if ! command -v python3.12 >/dev/null 2>&1; then
  add-apt-repository -y ppa:deadsnakes/ppa
  apt-get update -y
fi
apt-get install -y python3.12 python3.12-venv python3.12-dev
python3.12 --version

# 时区设为北京时间（定时任务 15:30 按北京时间跑）
timedatectl set-timezone Asia/Shanghai || ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime

# ---------- 2. 交换空间（2G 内存机器的关键步骤） ----------
echo "--- [2/9] 检查并创建 2G 交换空间 ---"
if [ "$(free -m | awk '/^Swap:/ {print $2}')" -eq 0 ]; then
  fallocate -l 2G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=2048
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  grep -q "^/swapfile" /etc/fstab || echo "/swapfile none swap sw 0 0" >> /etc/fstab
  echo "已创建 2G swap。"
else
  echo "已有 swap，跳过。"
fi
free -h

# ---------- 3. 解包到 /opt ----------
echo "--- [3/9] 解包应用到 /opt ---"
mkdir -p /opt/ashare-predict /opt/lead-gen
# 注意：tar 包里不含 data/*.db（A股）和权重，解包不会覆盖服务器上已有的
# 数据库和 models/kronos-small，重复运行是安全的。
tar -xzf "$ASHARE_TGZ" -C /opt/ashare-predict --strip-components=1
tar -xzf "$LEADGEN_TGZ" -C /opt/lead-gen --strip-components=1
mkdir -p /opt/ashare-predict/data /opt/ashare-predict/models /opt/ashare-predict/discussions \
         /opt/lead-gen/data /opt/lead-gen/logs /opt/lead-gen/import
ls /opt/ashare-predict /opt/lead-gen

# ---------- 4. 虚拟环境 + 依赖 ----------
echo "--- [4/9] 建 venv 并安装依赖 ---"
for app in /opt/ashare-predict /opt/lead-gen; do
  if [ ! -x "$app/.venv/bin/python" ]; then
    python3.12 -m venv "$app/.venv"
  fi
  "$app/.venv/bin/pip" install --quiet --upgrade pip
  "$app/.venv/bin/pip" install --no-cache-dir --retries 5 --timeout 120 \
    -r "$app/requirements.txt"
done
echo "两个应用的 requirements.txt 安装完成。"

# ---------- 5. torch CPU 版（只给 A股用） ----------
echo "--- [5/9] 安装 torch（CPU 版，供 Kronos 用）---"
if ! /opt/ashare-predict/.venv/bin/python -c "import torch" 2>/dev/null; then
  # 先试 PyTorch 官方 CPU 源，失败则用阿里云镜像源（同云厂商，国内快）
  if ! /opt/ashare-predict/.venv/bin/pip install --no-cache-dir --retries 5 --timeout 180 \
        torch --index-url https://download.pytorch.org/whl/cpu; then
    echo "官方源安装失败，改用阿里云 PyTorch CPU 镜像源重试..."
    /opt/ashare-predict/.venv/bin/pip install --no-cache-dir --retries 5 --timeout 180 \
      torch --index-url https://mirrors.aliyun.com/pytorch-wheels/cpu/
  fi
fi
/opt/ashare-predict/.venv/bin/python -c "import torch; print('torch', torch.__version__)"

# ---------- 6. Kronos 代码 + 权重 ----------
echo "--- [6/9] 准备 Kronos 代码与权重 ---"
cd /opt/ashare-predict
if [ ! -f models/kronos-repo/model.py ]; then
  git clone --depth 1 https://github.com/shiyu-coder/Kronos models/kronos-repo
else
  echo "Kronos 代码已存在，跳过克隆。"
fi

/opt/ashare-predict/.venv/bin/pip install --quiet --no-cache-dir huggingface_hub || true
if [ ! -f models/kronos-small/model.safetensors ] && [ ! -f models/kronos-small/pytorch_model.bin ]; then
  echo "下载 Kronos-small 权重（约 100MB），先试 hf-mirror 国内镜像..."
  /opt/ashare-predict/.venv/bin/python - <<'PYEOF'
import os, sys
from huggingface_hub import snapshot_download
dest = "/opt/ashare-predict/models/kronos-small"
for endpoint in ("https://hf-mirror.com", "https://huggingface.co"):
    os.environ["HF_ENDPOINT"] = endpoint
    try:
        print(f"尝试从 {endpoint} 下载 ...", flush=True)
        snapshot_download(repo_id="shiyu-coder/Kronos-small",
                          local_dir=dest, local_dir_use_symlinks=False,
                          max_workers=2)
        print("权重下载完成。", flush=True)
        break
    except Exception as e:  # noqa: BLE001 - 换下一个镜像源重试
        print(f"{endpoint} 下载失败：{e}", flush=True)
else:
    print("ERROR: 两个镜像源都下载失败，请检查服务器网络后重新运行本脚本。")
    sys.exit(1)
PYEOF
else
  echo "Kronos 权重已存在，跳过下载。"
fi
ls -la models/kronos-small/ | head -20

# 验证 Kronos 能否加载（只验证，不启动服务；失败会告警但不中断部署）
echo "验证 Kronos 加载..."
cd /opt/ashare-predict
if timeout 300 ./.venv/bin/python -c \
  "from app.predict import kronos_available; ok, err = kronos_available(); print('Kronos 加载成功' if ok else 'Kronos 加载失败：' + err); raise SystemExit(0 if ok else 1)"; then
  KRONOS_OK=1
else
  KRONOS_OK=0
  echo "警告：Kronos 未能加载。服务仍会启动，但预测会回落到基线模型，"
  echo "      请在部署后检查 /health 的 predictor 字段并排查。"
fi

# ---------- 7. 写 .env（不含任何真实密钥） ----------
echo "--- [7/9] 写 .env（LLM 一律 mock，不配真实 key）---"
cat > /opt/ashare-predict/.env <<'EOF'
# A股预测平台 · 服务器环境变量（无真实密钥）
DATA_SOURCE=auto
PREDICTOR=auto
SCHEDULER_ENABLED=true
TZ=Asia/Shanghai
KRONOS_MODEL_DIR=models/kronos-small
KRONOS_REPO_DIR=models/kronos-repo
NEWS_MODE=auto
LLM_MODE=mock
DISCUSSIONS_DIR=discussions
EOF

cat > /opt/lead-gen/.env <<'EOF'
# 自动获客工作台 · 服务器环境变量（无真实密钥）
DATABASE_PATH=/opt/lead-gen/data/lead_gen.db
COLLECT_ADAPTER=mock
LLM_MODE=mock
LLM_PROVIDER=deepseek
EOF
chmod 600 /opt/ashare-predict/.env /opt/lead-gen/.env

# ---------- 8. systemd 服务（开机自启、失败自动重启） ----------
echo "--- [8/9] 写 systemd 服务 ---"
cat > /etc/systemd/system/ashare-predict.service <<'EOF'
[Unit]
Description=A股预测平台（Kronos + 资讯 + AI讨论组）
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/ashare-predict
EnvironmentFile=/opt/ashare-predict/.env
Environment=DB_PATH=/opt/ashare-predict/data/ashare.db
Environment=OMP_NUM_THREADS=2
Environment=MKL_NUM_THREADS=2
ExecStart=/opt/ashare-predict/.venv/bin/uvicorn app.main:app --host 0.0.0.0 --port 8003
Restart=on-failure
RestartSec=10
TimeoutStartSec=600
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/lead-gen.service <<'EOF'
[Unit]
Description=自动获客工作台
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/lead-gen
EnvironmentFile=/opt/lead-gen/.env
Environment=DATABASE_PATH=/opt/lead-gen/data/lead_gen.db
ExecStart=/opt/lead-gen/.venv/bin/uvicorn app.main:app --host 0.0.0.0 --port 8002
Restart=on-failure
RestartSec=10
TimeoutStartSec=300
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable ashare-predict.service lead-gen.service

# ---------- 9. 防火墙 ----------
echo "--- [9/9] 放行端口 22 / 8002 / 8003 ---"
ufw allow 22/tcp >/dev/null 2>&1 || true
ufw allow 8002/tcp >/dev/null 2>&1 || true
ufw allow 8003/tcp >/dev/null 2>&1 || true
ufw --force enable || echo "警告：ufw 启用失败，请手动检查（不影响服务本机运行）。"
ufw status | head -20

# ---------- 冒烟测试 ----------
# A股冒烟测试会自己在 8003 端口起一个临时服务（用临时库，不碰真实数据），
# 所以必须在 systemd 服务启动之前跑，避免端口冲突。
echo "=== 冒烟测试：A股平台（自带临时服务，约需几分钟）==="
cd /opt/ashare-predict
set +e
./.venv/bin/python scripts/smoke_test.py 2>&1 | tee /tmp/ashare-smoke.log
ASHARE_SMOKE=$?
set -e
if [ "$ASHARE_SMOKE" -eq 0 ]; then echo "A股冒烟测试：全部通过。"; else echo "A股冒烟测试：有失败项（退出码 $ASHARE_SMOKE），详见 /tmp/ashare-smoke.log"; fi

echo "=== 启动两个服务 ==="
systemctl restart ashare-predict.service lead-gen.service

echo "=== 冒烟测试：获客平台（进程内测试，不占端口）==="
cd /opt/lead-gen
set +e
./.venv/bin/python scripts/smoke_test.py 2>&1 | tee /tmp/leadgen-smoke.log
LEADGEN_SMOKE=$?
set -e
if [ "$LEADGEN_SMOKE" -eq 0 ]; then echo "获客冒烟测试：全部通过。"; else echo "获客冒烟测试：有失败项（退出码 $LEADGEN_SMOKE），详见 /tmp/leadgen-smoke.log"; fi

# ---------- 健康检查 ----------
wait_health() {
  local port="$1" name="$2" i=0
  while [ "$i" -lt 30 ]; do
    if curl -fsS "http://127.0.0.1:${port}/health" >/dev/null 2>&1; then
      echo "${name} 健康检查通过（端口 ${port}）。"
      return 0
    fi
    i=$((i + 1)); sleep 10
  done
  echo "警告：${name} 5 分钟内未通过健康检查，查日志：journalctl -u ${name} -n 100"
  return 1
}
echo "=== 健康检查（A股首次启动要加载 torch + Kronos，请耐心等）==="
wait_health 8003 "ashare-predict" || true
wait_health 8002 "lead-gen" || true

echo "--- A股 /health ---"
curl -s http://127.0.0.1:8003/health | python3.12 -m json.tool 2>/dev/null \
  || curl -s http://127.0.0.1:8003/health || echo "A股 /health 暂不可达"
echo "--- 获客 /health ---"
curl -s http://127.0.0.1:8002/health | python3.12 -m json.tool 2>/dev/null \
  || curl -s http://127.0.0.1:8002/health || echo "获客 /health 暂不可达"

PUB_IP="$(curl -fsS --max-time 5 http://100.100.100.200/latest/meta-data/eipv4 2>/dev/null \
  || curl -fsS --max-time 5 https://ifconfig.me 2>/dev/null || echo "<服务器公网IP>")"

echo
echo "================ 部署完成 ================"
echo "A股预测平台：http://${PUB_IP}:8003  （Kronos 加载：$([ "$KRONOS_OK" = 1 ] && echo 成功 || echo 失败，见上文警告)）"
echo "获客工作台：http://${PUB_IP}:8002"
echo "冒烟测试：A股退出码 $ASHARE_SMOKE（0=全过），获客退出码 $LEADGEN_SMOKE（0=全过）"
echo
echo "下一步必做：去阿里云控制台 → ECS 安全组，放行入方向 8002 和 8003 端口，"
echo "否则只能在服务器本机打开，浏览器从外面打不开。"
echo "看日志：journalctl -u ashare-predict -f  /  journalctl -u lead-gen -f"
echo "重启服务：systemctl restart ashare-predict lead-gen"
echo "=========================================="
