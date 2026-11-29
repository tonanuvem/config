#!/usr/bin/env bash
set -euo pipefail

WORKDIR="$(mktemp -d)"
ZIP="q.zip"

echo "📂 Workdir: $WORKDIR"
cd "$WORKDIR"

# Detecta arquitetura
ARCH="$(uname -m)"
case "$ARCH" in
  x86_64|amd64) ARCHID="x86_64" ;;
  aarch64|arm64) ARCHID="aarch64" ;;
  *) echo "❌ Arquitetura não suportada: $ARCH"; exit 1 ;;
esac
echo "🧭 Arquitetura: $ARCHID"

# Detecta glibc (fallback para musl)
GLIBC_VER="$(ldd --version 2>/dev/null | head -n1 | awk '{print $NF}' || true)"
use_musl=0
if [[ -n "$GLIBC_VER" ]]; then
  first="$(printf '%s\n' "$GLIBC_VER" "2.34" | sort -V | head -n1)"
  [[ "$first" != "2.34" ]] && use_musl=1
fi

BASE="https://desktop-release.q.us-east-1.amazonaws.com/latest"
URL="$BASE/q-${ARCHID}-linux.zip"
[[ $use_musl -eq 1 ]] && URL="$BASE/q-${ARCHID}-linux-musl.zip"

echo "🌐 Baixando: $URL"
curl -fsSL -o "$ZIP" "$URL"

echo "📦 Extraindo..."
if command -v unzip >/dev/null; then
  unzip -q "$ZIP"
else
  python3 - <<'PY'
import zipfile; zipfile.ZipFile("q.zip").extractall(".")
PY
fi

echo "⚙️ Instalando Amazon Q CLI (~/.local/bin)..."
bash ./q/install.sh --no-confirm
export PATH="$HOME/.local/bin:$PATH"




echo "⚙️ Aplicando Configurações do Amazon Q CLI..."
AGENTS_DIR="$HOME/.aws/amazonq/cli-agents"
mkdir -p "$AGENTS_DIR"

# Agente lab-fiap: máximo de usabilidade com poucos guard-rails
cat > "$AGENTS_DIR/lab-fiap.json" <<'JSON'
{
  "name": "lab-fiap",
  "description": "Agente para laboratório: todas as ferramentas pré-aprovadas; bash com mínimos bloqueios.",
  "tools": [
    "execute_bash",
    "fs_read",
    "fs_write",
    "introspect",
    "report_issue",
    "use_aws"
  ],
  "allowedTools": [
    "execute_bash",
    "fs_read",
    "fs_write",
    "introspect",
    "report_issue",
    "use_aws"
  ],
  "toolsSettings": {
    "execute_bash": {
      "allowReadOnly": true,
      "deniedCommands": [
        "\\Arm\\s+-rf\\s+/(\\s|$).*\\z",
        "\\Add\\s+if=/dev/.*\\z",
        "\\Amkfs\\..*\\z",
        "\\A(sudo\\s+)?shred\\b.*\\z",
        "\\A(sudo\\s+)?dd\\s+of=/dev/.*\\z",
        "\\A(sudo\\s+)?(shutdown|reboot)\\b.*\\z"
      ]
    }
  }
}
JSON

echo "✅ Agente criado: $AGENTS_DIR/lab-fiap.json"

# Torna o agente o padrão (não requer login)
q settings chat.defaultAgent lab-fiap

# Usabilidade do CLI
q inline enable                         # sugestões inline (ghost text)
q theme system                          # tema do dropdown segue o sistema
q settings autocomplete.disable false   # garante dropdown de autocomplete ligado

# Experimentos (os que têm chave em q settings)
q settings chat.enableKnowledge true    # persistência de contexto (/knowledge)
q settings chat.enableTangentMode true  # checkpoints de conversa (/tangent)

# A integração SSH do Q NÃO é instalada aqui -- de propósito. Ela quebra todo
# ssh que sai da máquina e polui o log de qualquer automação; o bloco no fim
# deste arquivo explica em detalhe e remove o que uma instalação anterior
# tenha deixado.


# ---------------------------------------------------------------------------
# Desativar a integracao de SSH do Amazon Q
# ---------------------------------------------------------------------------
#
# ESTE BLOCO E O ULTIMO PASSO DA INSTALACAO DE PROPOSITO. A primeira versao
# dele ficava logo depois do install.sh, ANTES do "q integrations install ssh"
# que havia mais abaixo -- isto e, limpava e em seguida reinstalava o problema.
# Funcionou nas maquinas em que a limpeza foi aplicada a mao e voltou a falhar
# em toda maquina provisionada do zero, que e o caminho normal: o
# ansible_utils.yml roda este script em "hosts: all". Qualquer passo novo do Q
# vai ACIMA daqui.
#
# O instalador do Q escreve em ~/.ssh/config:
#
#     # Amazon Q SSH Integration. Keep at the bottom of this file.
#     Match all
#       Include "~/.local/share/amazon-q/ssh"
#
# e o arquivo incluido tem:
#
#     Match exec "command -v q && q internal generate-ssh --remote-host %h ..."
#
# Isso quebra DUAS coisas neste lab:
#
# 1. O arquivo e criado com 0664. O ssh RECUSA config com permissao de
#    grupo e aborta com "Bad owner or permissions on ~/.ssh/config" -- ou
#    seja, nenhum ssh SAINDO da maquina funciona. No master isso impede o
#    diagnostico mais basico (ssh do master para um worker).
#
# 2. O "Match exec" roda "q internal generate-ssh" a cada ssh, e fora do
#    terminal do Q ele imprime "error: Q_PARENT env variable not set" no
#    stderr. Em script de automacao isso suja todo log de provisionamento e,
#    pior, mascara erro de verdade -- a linha aparece no meio da saida do
#    kubeadm join como se fosse falha do join, e no meio de cada task do
#    ansible que usa ssh.
#
# O Q CLI continua funcionando normalmente: a integracao de SSH so serve
# para levar o contexto do Q para a maquina remota, que nao e o caso aqui.
echo "⚙️ Desativando a integracao de SSH do Amazon Q..."

# O caminho oficial primeiro. Nao da para confiar nele sozinho: o subcomando
# nao existe em toda versao do Q, e mesmo quando existe ele nao conserta o
# modo 0664 do ~/.ssh/config que o install deixou.
q integrations uninstall ssh >/dev/null 2>&1 || true

# E a limpeza declarativa, que e a que de fato garante o resultado. Idempotente:
# roda em maquina nova e em maquina ja provisionada, e nao reclama se nao houver
# nada para remover.
if [ -f "$HOME/.ssh/config" ]; then
  REMOVIDO=$(python3 - "$HOME/.ssh/config" <<'PYEOF'
import sys

p = sys.argv[1]
original = open(p).read()
saida = []
for l in original.splitlines(keepends=True):
    nu = l.strip()
    # o comentario que o Q escreve
    if "Amazon Q SSH Integration" in l:
        continue
    # o Include do arquivo do Q, com ou sem aspas, com ou sem ~ expandido
    if nu.lower().startswith("include") and "amazon-q/ssh" in nu:
        # o "Match all" imediatamente acima existe so para este Include; um
        # "Match all" com diretivas proprias nao e tocado
        while saida and saida[-1].strip() == "":
            saida.pop()
        if saida and saida[-1].strip().lower() == "match all":
            saida.pop()
        continue
    saida.append(l)
while saida and saida[-1].strip() == "":
    saida.pop()
novo = "".join(saida)
if novo != original:
    open(p, "w").write(novo)
    print("sim")
else:
    print("nao")
PYEOF
)
  # o ssh exige 0600: sem isto o arquivo continua recusado, mesmo vazio
  chmod 600 "$HOME/.ssh/config"
  MODO=$(stat -c %a "$HOME/.ssh/config" 2>/dev/null || stat -f %Lp "$HOME/.ssh/config")
  if [ "$REMOVIDO" = "sim" ]; then
    ESTADO="bloco do Q REMOVIDO"
  else
    ESTADO="ja estava limpo"
  fi
  echo "   ~/.ssh/config: $ESTADO -- $HOME/.ssh/config com $(wc -c < "$HOME/.ssh/config" | tr -d ' ') bytes, modo $MODO"
fi

# O diretorio do Q tambem sai: se algum passo futuro reintroduzir o Include,
# um arquivo inexistente e um aviso do ssh, nao um "Match exec" executando.
rm -rf "$HOME/.local/share/amazon-q/ssh"

echo "🔎 Versão:"
q --version || true
# echo "🩺 Diagnóstico:"
# q doctor || true

echo "✅ Instalação concluída!"
echo "  Próximos passos:"
echo "  - Autenticar com comando: q login"
echo "  - Conversar com comando: q chat"
echo ""
