#!/usr/bin/env bash
#
# Instala o certificado do Burp como certificado de sistema no emulador Android.
#
# Compatível com Android 14+ (API 34+) que usa /apex/com.android.conscrypt/cacerts/
# como trust store principal (read-only APEX). Usa a técnica de tmpfs overlay.
# Também funciona com Android < 14 (caminho tradicional /system/etc/security/cacerts/).
#
# Uso: ./install-burp-cert.sh <caminho/para/cacert.der> [--reboot]
#
# Requisitos:
#   - openssl
#   - adb (Android SDK Platform Tools) — auto-detectado no Windows se não estiver no PATH
#   - Emulador iniciado com: emulator -avd <nome> -writable-system
#
set -euo pipefail

# --------------------------------------------------------------------------- #
# Validação de argumentos
# --------------------------------------------------------------------------- #
if [ "$#" -lt 1 ]; then
    echo "Uso: $0 <caminho/para/cacert.der> [--reboot]"
    echo ""
    echo "  Exporte o cert no Burp:"
    echo "    Proxy → Proxy settings → Import/export CA certificate"
    echo "    → Export → Certificate in DER format"
    echo ""
    echo "  Variáveis de ambiente opcionais:"
    echo "    ADB=<caminho/para/adb>   — sobrescreve o adb auto-detectado"
    exit 1
fi

DER_CERT="$1"

if [ ! -f "$DER_CERT" ]; then
    echo "[!] Arquivo não encontrado: $DER_CERT"
    exit 1
fi

# --------------------------------------------------------------------------- #
# Verifica openssl
# --------------------------------------------------------------------------- #
if ! command -v openssl >/dev/null 2>&1; then
    echo "[!] Dependência ausente: openssl"
    echo "    No Windows, instale via Git Bash (já vem incluso) ou baixe de"
    echo "    https://slproweb.com/products/Win32OpenSSL.html"
    exit 1
fi

# --------------------------------------------------------------------------- #
# Detectar adb — PATH, env ADB, ou locais comuns do Windows
# --------------------------------------------------------------------------- #
is_wsl() {
    [ -n "${WSL_DISTRO_NAME:-}" ] && return 0
    grep -qi microsoft /proc/version 2>/dev/null && return 0
    [ -d /mnt/c ] && return 0
    return 1
}

detect_adb() {
    # 1. Variável de ambiente explícita
    if [ -n "${ADB:-}" ] && [ -x "$ADB" ]; then
        echo "$ADB"
        return 0
    fi

    # 2. WSL: procurar adb.exe do Windows ANTES do PATH (que pode ter /usr/bin/adb Linux)
    if is_wsl; then
        # Descobre usuários Windows com SDK instalado
        local wsl_candidates=()
        for win_user in $(ls /mnt/c/Users/ 2>/dev/null); do
            wsl_candidates+=("/mnt/c/Users/$win_user/AppData/Local/Android/Sdk/platform-tools/adb.exe")
        done
        # Fallbacks comuns
        wsl_candidates+=(
            "/mnt/c/Android/Sdk/platform-tools/adb.exe"
            "/mnt/d/Android/Sdk/platform-tools/adb.exe"
        )
        if [ -n "${USERPROFILE:-}" ]; then
            local wp="${USERPROFILE//\\//}"
            wp="${wp/C:/\/mnt/c}"
            wsl_candidates+=("$wp/AppData/Local/Android/Sdk/platform-tools/adb.exe")
        fi
        for c in "${wsl_candidates[@]}"; do
            if [ -x "$c" ]; then
                echo "$c"
                return 0
            fi
        done
    fi

    # 3. PATH (fallback — pode achar /usr/bin/adb Linux ou adb.exe no Git Bash)
    if command -v adb >/dev/null 2>&1; then
        command -v adb
        return 0
    fi

    # 4. Locais comuns estilo Git Bash (/c/Users/...)
    local candidates=(
        "/c/Users/$USER/AppData/Local/Android/Sdk/platform-tools/adb.exe"
        "/c/Users/$USERNAME/AppData/Local/Android/Sdk/platform-tools/adb.exe"
        "/c/Android/Sdk/platform-tools/adb.exe"
        "$HOME/AppData/Local/Android/Sdk/platform-tools/adb.exe"
        "$LOCALAPPDATA/Android/Sdk/platform-tools/adb.exe"
    )

    if [ -n "${USERPROFILE:-}" ]; then
        local win_userprofile="${USERPROFILE//\\//}"
        win_userprofile="${win_userprofile/C:/\/c}"
        candidates+=("$win_userprofile/AppData/Local/Android/Sdk/platform-tools/adb.exe")
    fi

    for c in "${candidates[@]}"; do
        if [ -x "$c" ]; then
            echo "$c"
            return 0
        fi
    done

    return 1
}

ADB_BIN=""
if ! ADB_BIN=$(detect_adb); then
    echo "[!] adb não encontrado."
    echo ""
    if is_wsl; then
        echo "    Você está no WSL. Opções:"
        echo "    1) export ADB=/mnt/c/Users/SEU_USER/AppData/Local/Android/Sdk/platform-tools/adb.exe"
        echo "    2) Adicione ao PATH:  export PATH=\$PATH:/mnt/c/Users/SEU_USER/AppData/Local/Android/Sdk/platform-tools"
    else
        echo "    Opções:"
        echo "    1) Adicione ao PATH:  export PATH=\$PATH:/c/Users/SEU_USER/AppData/Local/Android/Sdk/platform-tools"
        echo "    2) Passe via env:     ADB=/c/Users/SEU_USER/AppData/Local/Android/Sdk/platform-tools/adb.exe $0 $1"
        echo "    3) Instale via Android SDK Manager → SDK Tools → Android SDK Platform-Tools"
    fi
    exit 1
fi

echo "[*] adb encontrado: $ADB_BIN"

# No WSL, o adb.exe do Windows precisa do ADB_SERVER_SOCKET para falar
# com o servidor adb rodando no host Windows
if is_wsl && [ -z "${ADB_SERVER_SOCKET:-}" ]; then
    echo "[!] ADB_SERVER_SOCKET não definido."
    echo "    No WSL, o adb.exe do Windows precisa dessa var para conectar ao servidor"
    echo "    adb que roda no host Windows (onde o emulador está)."
    echo ""
    echo "    Descubra o IP do host Windows:"
    echo "      cat /etc/resolv.conf | grep nameserver | awk '{print \$2}'"
    echo "    ou:"
    echo "      ip route show default | awk '{print \$3}'"
    echo ""
    echo "    Então exporte (substitua pelo IP):"
    echo "      export ADB_SERVER_SOCKET=tcp:<IP_DO_WINDOWS>:5037"
    exit 1
fi

if [ -n "${ADB_SERVER_SOCKET:-}" ]; then
    echo "[*] ADB_SERVER_SOCKET: $ADB_SERVER_SOCKET"
fi

# --------------------------------------------------------------------------- #
# Diretório temporário de trabalho
# --------------------------------------------------------------------------- #
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

PEM_CERT="$WORK_DIR/cacert.pem"

# --------------------------------------------------------------------------- #
# 1. Converter DER → PEM
# --------------------------------------------------------------------------- #
echo "[*] Convertendo DER → PEM..."
openssl x509 -inform DER -in "$DER_CERT" -out "$PEM_CERT"

# --------------------------------------------------------------------------- #
# 2. Calcular hash do subject (formato Android)
# --------------------------------------------------------------------------- #
echo "[*] Calculando hash do subject..."
HASH=$(openssl x509 -inform PEM -subject_hash_old -in "$PEM_CERT" | head -1)

if [ -z "$HASH" ]; then
    echo "[!] Falha ao calcular hash."
    exit 1
fi

CERT_NAME="${HASH}.0"
CERT_PATH="$WORK_DIR/$CERT_NAME"

cp "$PEM_CERT" "$CERT_PATH"

echo "[*] Certificado: $CERT_NAME"

# --------------------------------------------------------------------------- #
# 3. Verificar conexão ADB (com retry — emulador pode ainda estar bootando)
# --------------------------------------------------------------------------- #
echo "[*] Verificando conexão ADB..."

adb_start_server() {
    "$ADB_BIN" start-server >/dev/null 2>&1 || true
}

wait_for_device() {
    local retries=10
    while [ $retries -gt 0 ]; do
        if "$ADB_BIN" get-state >/dev/null 2>&1; then
            return 0
        fi
        echo "    [...] aguardando emulador responder ($retries tentativas restantes)"
        sleep 2
        retries=$((retries - 1))
    done
    return 1
}

adb_start_server

if ! wait_for_device; then
    echo "[!] Nenhum dispositivo/emulador conectado via ADB após 20s."
    echo ""
    echo "    Verifique:"
    echo "    1. O emulador está rodando?"
    echo "    2. Foi iniciado com  -writable-system  ?"
    echo "    3. Rodou  \"$ADB_BIN devices\"  e aparece emulator-5554?"
    echo "    4. Se aparecer 'unauthorized', aceite a depuração USB na tela do emulador."
    exit 1
fi

DEVICE=$("$ADB_BIN" get-state 2>/dev/null || echo "unknown")
echo "[*] Dispositivo conectado: $DEVICE"

# --------------------------------------------------------------------------- #
# 4. Detectar versão do Android
# --------------------------------------------------------------------------- #
ANDROID_SDK=$("$ADB_BIN" shell getprop ro.build.version.sdk 2>/dev/null | tr -d '[:space:]')
ANDROID_REL=$("$ADB_BIN" shell getprop ro.build.version.release 2>/dev/null | tr -d '[:space:]')
echo "[*] Android $ANDROID_REL (API $ANDROID_SDK)"

# --------------------------------------------------------------------------- #
# 5. Root + remount (sistema gravável) — com retry
# --------------------------------------------------------------------------- #
echo "[*] Solicitando root..."
"$ADB_BIN" root >/dev/null 2>&1

sleep 2
if ! "$ADB_BIN" get-state >/dev/null 2>&1; then
    echo "[*] Aguardando reconexão após root..."
    wait_for_device || true
fi

echo "[*] Remontando /system como gravável..."
RETRIES=3
REMOUNT_OK=false
while [ $RETRIES -gt 0 ]; do
    if "$ADB_BIN" remount >/dev/null 2>&1; then
        REMOUNT_OK=true
        break
    fi
    echo "    [...] retry remount ($RETRIES)"
    sleep 2
    RETRIES=$((RETRIES - 1))
done

if [ "$REMOUNT_OK" = false ]; then
    echo "[!] Falha no 'adb remount'."
    echo ""
    echo "    Causas mais comuns:"
    echo "    - Emulador NÃO foi iniciado com  -writable-system"
    echo "    - Sistema já está montado read-only (reinicie o emulador com a flag)"
    echo ""
    echo "    Encerre o emulador e reinicie com:"
    echo "      emulator -avd <nome> -writable-system -no-snapshot-load -no-audio -gpu swiftshader_indirect"
    exit 1
fi

# --------------------------------------------------------------------------- #
# 6. Instalar certificado — estratégia por versão do Android
# --------------------------------------------------------------------------- #
CONSCRYPT_DIR="/apex/com.android.conscrypt/cacerts"
SYSTEM_DIR="/system/etc/security/cacerts"
TMP_CERTS="/data/local/tmp/cacerts-overlay"

# 6a. Sempre empurra para /system (caminho legacy, ainda útil em algumas builds)
echo "[*] Enviando $CERT_NAME para $SYSTEM_DIR..."
"$ADB_BIN" push "$CERT_PATH" "$SYSTEM_DIR/$CERT_NAME"
"$ADB_BIN" shell chmod 644 "$SYSTEM_DIR/$CERT_NAME" 2>/dev/null || true

# 6b. Android 14+ (API 34+): trust store vive no APEX conscrypt (read-only)
#      Solução: tmpfs overlay — monta tmpfs sobre o dir, copia todos os certs
#      existentes + o novo, e reinicia o zygote para os apps releem.
if [ -n "$ANDROID_SDK" ] && [ "$ANDROID_SDK" -ge 34 ]; then
    echo ""
    echo "[*] Android 14+ detectado — aplicando tmpfs overlay em $CONSCRYPT_DIR"

    # Verifica se o dir conscrypt existe
    if ! "$ADB_BIN" shell "test -d $CONSCRYPT_DIR" >/dev/null 2>&1; then
        echo "[!] Diretório $CONSCRIPT_DIR não existe nesta build."
        echo "    O cert foi instalado em $SYSTEM_DIR apenas."
    else
        # Prepara área temporária com todos os certs existentes + o novo
        echo "[*] Copiando certs existentes para área temporária..."
        "$ADB_BIN" shell "rm -rf $TMP_CERTS && mkdir -p $TMP_CERTS"
        "$ADB_BIN" shell "cp $CONSCRYPT_DIR/* $TMP_CERTS/" 2>/dev/null || true

        # Empurra o novo cert para a área temporária
        echo "[*] Adicionando $CERT_NAME à área temporária..."
        "$ADB_BIN" push "$CERT_PATH" "$TMP_CERTS/$CERT_NAME"
        "$ADB_BIN" shell "chmod 644 $TMP_CERTS/$CERT_NAME"

        # Monta tmpfs sobre o dir read-only do APEX
        echo "[*] Montando tmpfs sobre $CONSCRYPT_DIR..."
        if ! "$ADB_BIN" shell "mount -t tmpfs tmpfs $CONSCRYPT_DIR" >/dev/null 2>&1; then
            echo "[!] Falha ao montar tmpfs. Tentando remount rw..."
            "$ADB_BIN" shell "mount -o remount,rw $CONSCRYPT_DIR" 2>/dev/null || true
        fi

        # Copia todos os certs (existentes + novo) para o tmpfs
        echo "[*] Copiando certs para o overlay..."
        "$ADB_BIN" shell "cp $TMP_CERTS/* $CONSCRYPT_DIR/"
        "$ADB_BIN" shell "chmod 644 $CONSCRYPT_DIR/*"

        # Ajusta contexto SELinux (necessário em algumas builds)
        "$ADB_BIN" shell "chcon u:object_r:system_file:s0 $CONSCRYPT_DIR/*" 2>/dev/null || true

        # Limpa área temporária
        "$ADB_BIN" shell "rm -rf $TMP_CERTS" 2>/dev/null || true

        echo "[+] Certificado instalado no trust store do Conscrypt (APEX)."

        # Reinicia o zygote para que os apps releiam a trust store
        # (sem isso, apps em execução mantêm a trust store antiga em cache)
        echo "[*] Reiniciando runtime para recarregar a trust store..."
        echo "    (o emulador vai reiniciar o Android — aguarde ~30s)"
        "$ADB_BIN" shell "stop; start" >/dev/null 2>&1 || true
    fi
else
    echo "[*] Android < 14 — cert instalado em $SYSTEM_DIR (caminho tradicional)."
fi

# --------------------------------------------------------------------------- #
# 7. (Opcional) Reboot completo
# --------------------------------------------------------------------------- #
REBOOT_FLAG="no"
if [ "${2:-}" = "--reboot" ] || [ "${2:-}" = "-r" ]; then
    REBOOT_FLAG="yes"
fi

if [ "$REBOOT_FLAG" = "yes" ]; then
    echo "[*] Reiniciando emulador..."
    "$ADB_BIN" reboot
    echo "[+] Emulador reiniciando."
    echo ""
    echo "[!] AVISO (Android 14+): o tmpfs overlay NÃO sobrevive a reboot."
    echo "    Após reiniciar, rode este script novamente (sem --reboot) para re-aplicar."
else
    echo ""
    echo "[*] Nota: para Android 14+, o overlay tmpfs é perdido a cada reboot."
    echo "    Rode este script novamente após cada reboot para re-instalar o cert."
fi

# --------------------------------------------------------------------------- #
# 8. Proxy do emulador (informativo)
# --------------------------------------------------------------------------- #
PROXY_HOST="10.0.2.2"
PROXY_PORT="8080"

echo ""
echo "=== Proxy do emulador ==="
echo "Para rotear o tráfego pelo Burp:"
echo "  $ADB_BIN shell settings put global http_proxy ${PROXY_HOST}:${PROXY_PORT}"
echo ""
echo "Para remover o proxy depois:"
echo "  $ADB_BIN shell settings put global http_proxy :0"
echo ""
echo "[+] Concluído!"
