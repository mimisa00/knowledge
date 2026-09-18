#!/usr/bin/env bash
#
# setup-gpu-host.sh
# 在 packet.ai (或其他裸機/雲端) GPU 主機上,一鍵建立:
#   1. CUDA Toolkit 13.0
#   2. Docker + NVIDIA Container Toolkit
#   3. llama.cpp server 的 docker-compose 環境
#   4. huggingface-cli 並下載所需模型
#
# 使用方式:
#   sudo bash setup-gpu-host.sh
#
# 建議先閱讀一遍腳本內容,依你實際的模型路徑 / HF_TOKEN 調整下方變數。

set -euo pipefail

# ============================================================
# 可自行調整的變數
# ============================================================
DISTRO="ubuntu2404"
ARCH="x86_64"
CUDA_VERSION="13-0"
CUDA_HOME_DIR="/usr/local/cuda-13.0"

COMPOSE_DIR="/home/ubuntu/llama-server"
HF_HOME_DIR="/root/.cache/huggingface"
HF_TOKEN="${HF_TOKEN:-}"   # 建議用環境變數帶入,避免寫死在腳本裡,例如: HF_TOKEN=xxxx sudo -E bash setup-gpu-host.sh

REAL_USER="${SUDO_USER:-$(whoami)}"
REAL_USER_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)

log() { echo -e "\n\033[1;32m==> $*\033[0m"; }
warn() { echo -e "\033[1;33m[警告] $*\033[0m"; }

require_root() {
    if [[ $EUID -ne 0 ]]; then
        echo "請用 sudo 或 root 身分執行此腳本 (sudo bash $0)" >&2
        exit 1
    fi
}

prompt_hf_token() {
    # 若已透過環境變數帶入 HF_TOKEN,就不再詢問
    if [[ -n "$HF_TOKEN" ]]; then
        log "偵測到已設定的 HF_TOKEN 環境變數,略過詢問"
        return
    fi

    # 非互動式終端機(例如被導管執行)就不詢問,直接跳過,交由後續 hf auth login 互動處理
    if [[ ! -t 0 ]]; then
        warn "非互動式環境,略過 HF_TOKEN 詢問"
        return
    fi

    echo
    read -r -p "是否現在輸入 Hugging Face Token (HF_TOKEN)? 之後會用來登入與下載模型 [y/N]: " answer
    case "$answer" in
        [yY]|[yY][eE][sS])
            read -r -s -p "請輸入 HF_TOKEN: " input_token
            echo
            HF_TOKEN="$input_token"
            if [[ -z "$HF_TOKEN" ]]; then
                warn "沒有輸入任何內容,將略過,稍後以互動方式登入"
            else
                log "已取得 HF_TOKEN,後續將自動用它登入 huggingface"
            fi
            ;;
        *)
            warn "略過 HF_TOKEN 輸入,稍後會改用互動方式執行 hf auth login"
            ;;
    esac
}

# ============================================================
# 1. 安裝 CUDA Toolkit 13.0
# ============================================================
install_cuda() {
    log "安裝 CUDA Toolkit ${CUDA_VERSION}"

    local tmpdir
    tmpdir=$(mktemp -d)
    pushd "$tmpdir" >/dev/null

    wget -q "https://developer.download.nvidia.com/compute/cuda/repos/${DISTRO}/${ARCH}/cuda-keyring_1.1-1_all.deb"
    dpkg -i cuda-keyring_1.1-1_all.deb

    rm -f /etc/apt/sources.list.d/cuda.list
    apt update -y
    apt install -y "cuda-toolkit-${CUDA_VERSION}"

    popd >/dev/null
    rm -rf "$tmpdir"

    # 將 CUDA 指令加入 PATH 與 LD_LIBRARY_PATH (寫入實際使用者的 ~/.bashrc)
    local bashrc="${REAL_USER_HOME}/.bashrc"
    if ! grep -q "${CUDA_HOME_DIR}/bin" "$bashrc" 2>/dev/null; then
        {
            echo "export PATH=${CUDA_HOME_DIR}/bin\${PATH:+:\${PATH}}"
            echo "export LD_LIBRARY_PATH=${CUDA_HOME_DIR}/lib64\${LD_LIBRARY_PATH:+:\${LD_LIBRARY_PATH}}"
        } >> "$bashrc"
        chown "$REAL_USER":"$REAL_USER" "$bashrc"
        log "已將 CUDA PATH 寫入 ${bashrc},請重新登入或執行 source ${bashrc} 生效"
    else
        log "CUDA PATH 已存在於 ${bashrc},略過"
    fi
}

# ============================================================
# 2. 安裝 Docker 與 NVIDIA Container Toolkit
# ============================================================
install_docker_nvidia_ctk() {
    if command -v docker >/dev/null 2>&1; then
        log "偵測到 docker 指令已存在,略過 get.docker.com 安裝腳本"
    else
        log "安裝 Docker"
        curl -fsSL https://get.docker.com | sh
    fi
    systemctl enable --now docker

    # 若 docker 官方 repo 造成 apt update 異常,可移除後重試
    if ! apt update -y; then
        warn "apt update 失敗,嘗試移除 docker.list 後重試"
        rm -f /etc/apt/sources.list.d/docker.list
        apt update -y
    fi

    if dpkg -s nvidia-container-toolkit >/dev/null 2>&1; then
        log "偵測到 nvidia-container-toolkit 已安裝,略過安裝步驟"
    else
        log "安裝 NVIDIA Container Toolkit"
        curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | \
            gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg

        curl -s -L https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list | \
            sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' | \
            tee /etc/apt/sources.list.d/nvidia-container-toolkit.list

        apt update -y
        apt install -y nvidia-container-toolkit
    fi

    nvidia-ctk runtime configure --runtime=docker || \
        warn "nvidia-ctk runtime configure 失敗(可能是受管理的 GPU 分享平台,/etc/docker/daemon.json 被鎖為唯讀且已預先設定好 nvidia runtime),略過此步驟繼續執行"
    systemctl restart docker

    log "產生 CDI (Container Device Interface) 定義檔"
    mkdir -p /etc/cdi
    nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml
    nvidia-ctk cdi list

    log "測試容器內是否可見 GPU"
    if docker run --rm --gpus all nvidia/cuda:13.0.0-base-ubuntu24.04 nvidia-smi; then
        log "GPU 測試成功 (--gpus all)"
    elif docker run --rm --device nvidia.com/gpu=all nvidia/cuda:13.0.0-base-ubuntu24.04 nvidia-smi; then
        log "GPU 測試成功 (--device nvidia.com/gpu=all)"
    else
        warn "GPU 測試失敗,請手動確認 docker 是否能存取 GPU,但不中斷後續流程"
    fi
}

# ============================================================
# 3. 建立 docker-compose 環境 (llama.cpp server)
# ============================================================
setup_compose_env() {
    log "建立 compose 目錄: ${COMPOSE_DIR}"
    mkdir -p "$COMPOSE_DIR"

    cat > "${COMPOSE_DIR}/.env" <<EOF
HF_HOME=${HF_HOME_DIR}
HF_TOKEN=${HF_TOKEN}
EOF

    cat > "${COMPOSE_DIR}/docker-compose.yml" <<'EOF'
services:

  llama:
    image: ghcr.io/ggml-org/llama.cpp:server-cuda
    container_name: llama
    devices:
      - nvidia.com/gpu=all
    ipc: host
    ports:
      - "8000:8000"
    environment:
      - HF_HOME=${HF_HOME}
      - HF_HUB_OFFLINE=1
    volumes:
      - ${HF_HOME}:${HF_HOME}
    command: >
      -m       ${HF_HOME}/hub/models--unsloth--Qwen3.8-27B-GGUF/snapshots/4ca720788d1e01f1bff70c033e0d0028fd02e502/Qwen3.8-27B-UD-Q6_K_XL.gguf
      --mmproj ${HF_HOME}/hub/models--unsloth--Qwen3.8-27B-GGUF/snapshots/4ca720788d1e01f1bff70c033e0d0028fd02e502/mmproj-F16.gguf
      --cache-type-k q8_0
      --cache-type-v q8_0
      --spec-type draft-mtp
      --spec-draft-n-max 4
      --batch-size 8192
      --ubatch-size 8192
      -ngl 99
      -fa auto
      --parallel 1
      --ctx-size 262144
      -np 1
      --repeat-penalty 1.0
      --presence-penalty 0.0
      --jinja
      --reasoning-format deepseek
      --reasoning-preserve
      --alias Qwen3.8-27B
      --host 0.0.0.0
      --port 8000
    restart: unless-stopped
EOF

    log "compose 檔案已建立:"
    echo "  ${COMPOSE_DIR}/.env"
    echo "  ${COMPOSE_DIR}/docker-compose.yml"
    warn "command 區塊中的 snapshot hash (例如 4ca7207... ) 是特定版本快照,"
    warn "實際下載完成後請確認路徑是否一致,必要時手動修改 docker-compose.yml"
}

# ============================================================
# 4. 安裝 huggingface-cli、登入並下載模型
# ============================================================
install_hf_and_download() {
    # hf CLI 是以 root 身分安裝(整支腳本用 root 執行),所以 bin 目錄在 /root/.local/bin
    export PATH="/root/.local/bin:${PATH}"

    if command -v hf >/dev/null 2>&1; then
        log "偵測到 hf 指令已存在,略過安裝"
    else
        log "安裝 hf CLI 所需的 python3-venv"
        apt update -y
        apt install -y python3-venv "python$(python3 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')-venv"

        # 若先前曾因缺少 venv 依賴而安裝失敗,可能留下沒有 pip 的殘破 venv,先清掉避免安裝腳本誤判為「已存在」而重複使用
        if [[ -d /root/.hf-cli/venv ]] && ! /root/.hf-cli/venv/bin/python -m pip --version >/dev/null 2>&1; then
            warn "偵測到殘破的 hf-cli 虛擬環境 (缺少 pip),清除後重新安裝"
            rm -rf /root/.hf-cli
        fi

        log "安裝 huggingface-cli"
        curl -LsSf https://hf.co/cli/install.sh | bash
        export PATH="/root/.local/bin:${PATH}"
    fi

    # 將 hf CLI 的 bin 目錄永久加入 PATH (寫入 root 的 ~/.bashrc,因為 hf CLI 是以 root 身分安裝在 /root/.hf-cli 底下)
    if ! grep -q '/root/.local/bin' /root/.bashrc 2>/dev/null; then
        echo 'export PATH="/root/.local/bin:$PATH"' >> /root/.bashrc
        log "已將 /root/.local/bin 寫入 /root/.bashrc,請重新登入或執行 source /root/.bashrc 生效"
    fi

    if hf auth whoami >/dev/null 2>&1; then
        log "偵測到已登入 huggingface,略過登入步驟"
    elif [[ -n "$HF_TOKEN" ]]; then
        log "使用 HF_TOKEN 登入 huggingface"
        hf auth login --token "$HF_TOKEN"
    else
        warn "未偵測到 HF_TOKEN 環境變數,將以互動方式登入"
        hf auth login
    fi

    log "下載模型檔案"
    hf download hf://unsloth/Qwen3.8-27B-GGUF/Qwen3.8-27B-UD-Q6_K_XL.gguf
    hf download hf://unsloth/Qwen3.8-27B-GGUF/mmproj-F16.gguf
}

# ============================================================
# 主流程
# ============================================================
# ============================================================
# 5. 啟動 llama.cpp server
# ============================================================
start_llama_server() {
    log "啟動 llama.cpp server (docker compose up -d)"
    (cd "$COMPOSE_DIR" && docker compose up -d)
    log "容器已啟動,查看即時 log:"
    echo "  cd ${COMPOSE_DIR} && docker compose logs -f llama"
    cd /home/ubuntu/llama-server && docker compose logs -f llama
}

# ============================================================
# 主流程
# ============================================================
main() {
    require_root
    prompt_hf_token

    log "開始建立 GPU 主機環境"

    install_cuda
    install_docker_nvidia_ctk
    setup_compose_env
    install_hf_and_download
    start_llama_server

    log "全部完成!llama.cpp server 已在 0.0.0.0:8000 啟動"
}

main "$@"
