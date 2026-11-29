#!/usr/bin/env sh
#
# Remove a integracao de SSH do Amazon Q de ~/.ssh/config.
#
# POR QUE ESTE ARQUIVO EXISTE
# ---------------------------
# O instalador do Amazon Q escreve, no fim de ~/.ssh/config:
#
#     # Amazon Q SSH Integration. Keep at the bottom of this file.
#     Match all
#       Include "~/.local/share/amazon-q/ssh"
#
# e o arquivo incluido tem:
#
#     Match exec "command -v q && q internal generate-ssh --remote-host %h ..."
#
# Duas consequencias, as duas encontradas neste lab:
#
# 1. O arquivo nasce com 0664. O ssh RECUSA config com permissao de grupo e
#    aborta com "Bad owner or permissions on ~/.ssh/config": nenhum ssh SAINDO
#    da maquina funciona. No master isso impede o diagnostico mais basico, que
#    e um ssh do master para um worker.
#
# 2. O "Match exec" roda "q internal generate-ssh" a CADA ssh, e fora do
#    terminal do Q ele imprime no stderr:
#
#        error: Q_PARENT env variable not set
#
#    Como o ansible conversa com os nos por ssh, essa linha aparece no meio da
#    saida do playbook e no meio da saida de qualquer script de provisionamento
#    -- inclusive no meio do kubeadm join, onde parece falha do join. Foi assim
#    que ela foi notada.
#
# O Q CLI continua funcionando. A integracao de SSH so serve para levar o
# contexto do Q para a maquina remota, que nao e o caso aqui.
#
# ONDE ISTO RODA
# --------------
# - em cada no, como task do ansible/ansible_utils.yml (modulo "script"), a
#   cada ajustar.sh -- inclusive em no que ja estava provisionado;
# - no code-server, chamado no inicio do genai/ajustar.sh, porque e de la que
#   o ansible abre os ssh e e la que a poluicao aparece;
# - a mao, em qualquer maquina: sh limpar-q-ssh.sh
#
# O amazon-q-install.sh carrega uma COPIA desta limpeza no fim dele. Nao e
# descuido: o ansible baixa aquele script sozinho via wget, sem o resto do
# repositorio, entao ele tem de ser auto-contido. Mudanca aqui pede a mesma
# mudanca la.

CONFIG="$HOME/.ssh/config"

# O caminho oficial primeiro. Nao da para confiar nele sozinho: o subcomando
# nao existe em toda versao do Q e, quando existe, nao conserta o modo 0664
# que o install deixou no ~/.ssh/config.
if command -v q >/dev/null 2>&1; then
  q integrations uninstall ssh >/dev/null 2>&1 || true
fi

if [ -f "$CONFIG" ]; then
  REMOVIDO=$(python3 - "$CONFIG" <<'PYEOF'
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
  chmod 600 "$CONFIG"
  MODO=$(stat -c %a "$CONFIG" 2>/dev/null || stat -f %Lp "$CONFIG")
  if [ "$REMOVIDO" = "sim" ]; then
    ESTADO="bloco do Q REMOVIDO"
  else
    ESTADO="ja estava limpo"
  fi
  echo "limpar-q-ssh: $ESTADO -- $CONFIG com $(wc -c < "$CONFIG" | tr -d ' ') bytes, modo $MODO"
else
  echo "limpar-q-ssh: $CONFIG nao existe, nada a fazer"
fi

# O arquivo incluido tambem sai: se algum passo futuro reintroduzir o Include,
# um arquivo inexistente e um aviso do ssh, nao um "Match exec" executando.
rm -rf "$HOME/.local/share/amazon-q/ssh"
