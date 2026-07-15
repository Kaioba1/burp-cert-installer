# Burp CA Installer — Emulador Android

Instala o certificado CA do Burp Suite como **certificado de sistema** no emulador Android, permitindo interceptar tráfego HTTPS de apps que não confiam em certs de usuário.

Compatível com **Android 4 até 17+** (API 37), incluindo a mudança de trust store do Android 14+ (`/apex/com.android.conscrypt/cacerts/`).

---

## Como funciona

O Android 7+ (API 24) deixou de confiar em certificados de usuário para conexões TLS de apps. A única forma de interceptar tráfego sem bypass adicional é instalar a CA como **certificado de sistema**.

A partir do **Android 14 (API 34)**, a trust store de sistema mudou para um módulo APEX read-only (`/apex/com.android.conscrypt/cacerts/`), e o caminho tradicional `/system/etc/security/cacerts/` deixou de ser lido. O script usa a técnica de **tmpfs overlay** para contornar isso: monta um tmpfs sobre o diretório APEX, copia todos os certs existentes + o do Burp, e reinicia o runtime para os apps releem a trust store.

| Versão do Android | Trust store | Técnica usada |
|---|---|---|
| < 14 (API < 34) | `/system/etc/security/cacerts/` | `adb push` direto (sistema gravável) |
| 14+ (API 34+) | `/apex/com.android.conscrypt/cacerts/` | tmpfs overlay + `stop; start` |

---

## Pré-requisitos

### 1. OpenSSL

- **Linux / WSL / Git Bash:** geralmente já vem instalado
- **Windows (sem Git Bash):** [Win32 OpenSSL](https://slproweb.com/products/Win32OpenSSL.html)

### 2. ADB (Android SDK Platform-Tools)

O script auto-detecta o `adb` em:

1. Variável de ambiente `ADB` (se definida)
2. WSL: `/mnt/c/Users/*/AppData/Local/Android/Sdk/platform-tools/adb.exe`
3. PATH
4. Locais comuns estilo Git Bash (`/c/Users/...`)

### 3. Emulador com sistema gravável

O emulador **precisa** ser iniciado com `-writable-system` para permitir escrita em `/system`.

---

## Passo a passo

### Passo 1 — Exportar o certificado do Burp

No Burp Suite:

1. **Proxy** → **Proxy settings**
2. **Import/export CA certificate**
3. **Export** → **Certificate in DER format**
4. Salve como `cacert.der`

### Passo 2 — Iniciar o emulador com sistema gravável

**Windows (PowerShell):**

```powershell
& "C:\Users\SEU_USER\AppData\Local\Android\Sdk\emulator\emulator.exe" `
  -avd <nome_do_avd> `
  -writable-system `
  -no-snapshot-load `
  -no-audio `
  -gpu swiftshader_indirect
```

| Flag | Motivo |
|---|---|
| `-writable-system` | Permite escrita em `/system` (obrigatório) |
| `-no-snapshot-load` | Evita carregar snapshot corrompido/incompatível |
| `-no-audio` | Evita erro `Failed to load virtio-snd` |
| `-gpu swiftshader_indirect` | Evita erro `glTexImage2D` (renderização GL por software) |

**Linux/macOS:**

```bash
emulator -avd <nome_do_avd> -writable-system -no-snapshot-load
```

Espere o boot completo do Android (~30s).

### Passo 3 — (WSL apenas) Configurar ADB_SERVER_SOCKET

No WSL, o `adb.exe` do Windows precisa de uma variável de ambiente para conectar ao servidor ADB que roda no host Windows (onde o emulador está).

Descubra o IP do host Windows:

```bash
ip route show default | awk '{print $3}'
# ex: 172.18.96.1
```

Exporte a variável:

```bash
export ADB_SERVER_SOCKET=tcp:172.18.96.1:5037
```

Dica: adicione ao `~/.zshrc` ou `~/.bashrc` para persistir:

```bash
echo 'export ADB_SERVER_SOCKET=tcp:$(ip route show default | awk "{print \$3}"):5037' >> ~/.zshrc
```

> **Nota:** o IP do host Windows pode mudar a cada reinicialização do WSL. Se o script não encontrar o emulador, re-execute o `export` acima.

### Passo 4 — Executar o script

```bash
./install-burp-cert.sh cacert.der
```

Para reiniciar o emulador automaticamente ao final:

```bash
./install-burp-cert.sh cacert.der --reboot
```

### Passo 5 — Configurar o proxy do emulador

Roteie o tráfego do emulador para o Burp:

```bash
adb shell settings put global http_proxy 10.0.2.2:8080
```

> `10.0.2.2` é o IP que mapeia para `localhost` do host dentro do emulador Android.

Para remover o proxy depois:

```bash
adb shell settings put global http_proxy :0
```

---

## Uso

```
Uso: ./install-burp-cert.sh <caminho/para/cacert.der> [--reboot]

Variáveis de ambiente opcionais:
  ADB=<caminho/para/adb>          Sobrescreve o adb auto-detectado
  ADB_SERVER_SOCKET=tcp:<ip>:5037 Necessário no WSL para conectar ao adb do Windows
```

---

## Plataformas suportadas

| Plataforma | Suporte | Notas |
|---|---|---|
| **WSL (Windows Subsystem for Linux)** | Sim | Auto-detecta `adb.exe` em `/mnt/c/Users/*/...`; requer `ADB_SERVER_SOCKET` |
| **Git Bash (Windows)** | Sim | Auto-detecta `adb.exe` em `/c/Users/*/...` |
| **Linux nativo** | Sim | Usa `adb` do PATH ou variável `ADB` |
| **macOS** | Sim | Usa `adb` do PATH ou variável `ADB` |

---

## Limitações

### Android 14+ — overlay tmpfs é volátil

O tmpfs overlay **não sobrevive a reboot**. Após reiniciar o emulador, rode o script novamente para re-instalar o certificado:

```bash
./install-burp-cert.sh cacert.der
```

Isso não é necessário para Android < 14 (o cert persiste em `/system`).

### Certificate Pinning

O script resolve o erro `trust anchor for certification path not found` (cert não confiável). Se o app alvo usar **certificate pinning**, ele vai rejeitar o cert do Burp mesmo com a CA de sistema instalada.

Sintomas: funciona no navegador do Android mas não no app alvo, ou erro `certificate pinning failure`.

Solução — Frida com script de unpinning:

```bash
pip install frida-tools

# Descubra a arquitetura do emulador
adb shell getprop ro.product.cpu.abi
# x86_64 → frida-server-XX.X.X-android-x86_64

# Push e rode o frida-server
adb push frida-server /data/local/tmp/
adb shell "chmod 755 /data/local/tmp/frida-server"
adb shell "/data/local/tmp/frida-server &"

# Rode o unpinning contra o app alvo
frida -U -f <package.name> -l unpinning.js --no-pause
```

Script de unpinning universal: [httptoolkit/frida-android-unpinning](https://github.com/httptoolkit/frida-android-unpinning)

Ou mais simples com objection:

```bash
pip install objection
objection -g <package.name> explore
# dentro do prompt:
android sslpinning disable
```

---

## Troubleshooting

### `Failed to load virtio-snd` / `error while loading state for instance`

Snapshot corrompido ou incompatível. Inicie o emulador com:

```
-no-snapshot-load -no-audio -gpu swiftshader_indirect
```

### `WHPX: Unexpected VP exit code 4`

Problema de virtualização no Windows. Verifique:

- Hyper-V / WHPX habilitado:
  ```powershell
  Get-WindowsOptionalFeature -Online -FeatureName HypervisorPlatform
  ```
- Conflito com Docker Desktop / VirtualBox / VMware (feche-os)

### `adb: device offline`

O emulador ainda está bootando. Aguarde 30s e tente novamente.

### `adb: unauthorized`

Aceite o diálogo de depuração USB na tela do emulador.

### `adb remount` falha

O emulador não foi iniciado com `-writable-system`. Encerre e reinicie com a flag.

### `trust anchor for certification path not found` após instalar

Se o cert foi instalado mas o erro persiste:

1. Confirme a versão do Android (`adb shell getprop ro.build.version.sdk`)
2. Se API >= 34, o script deve ter aplicado o tmpfs overlay — se não, rode novamente
3. Se persistir, pode ser certificate pinning (veja seção acima)

---

## Arquivos

```
burp-cert-installer/
├── install-burp-cert.sh   # Script principal
└── README.md              # Este arquivo
```
