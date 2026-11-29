#!/bin/bash

# ============================================================
# CONFIGURAÇÕES
# ============================================================

export ANSIBLE_PYTHON_INTERPRETER=auto_silent
export ANSIBLE_DEPRECATION_WARNINGS=false

# Some tanto "skipping" (task com when que nao bateu) quanto "ok" (task
# rodou e nao mudou nada): sobra so "changed", "failed" e o PLAY RECAP
# de cada playbook, que resume por host sem depender das duas linhas
# acima. E o log fica curto o bastante para acompanhar aula ao vivo.
export ANSIBLE_DISPLAY_SKIPPED_HOSTS=false
export ANSIBLE_DISPLAY_OK_HOSTS=false

# VM de lab e efemera e reaproveita IPs: sem isto o Ansible aborta
# com "Host key verification failed" por chave antiga no known_hosts.
export ANSIBLE_HOST_KEY_CHECKING=false

# profile_tasks/timer (tempo por task e por playbook) serviram para
# dimensionar os tetos de async das tasks de apt por medicao, em vez de
# palpite -- ja aplicado nos playbooks. Deixados ligados, imprimiam um
# carimbo de horario antes de CADA task e um ranking no fim de CADA
# playbook, o que dominava o log. O heartbeat e o resumo de tempos
# abaixo, que sao nossos, cobrem o que importa no dia a dia; para
# medir de novo, reativar so os dois exports removidos aqui.

cd ~/environment/config/ubuntu-vm || exit 1

# ============================================================
# LOCALIZAR ANSIBLE
# ============================================================

ANSIBLE_PLAYBOOK="$(command -v ansible-playbook 2>/dev/null || true)"

if [ -z "$ANSIBLE_PLAYBOOK" ]; then

    if [ -x "/tmp/fiap/ansible_venv/bin/ansible-playbook" ]; then
        ANSIBLE_PLAYBOOK="/tmp/fiap/ansible_venv/bin/ansible-playbook"
    else
        echo ""
        echo "❌ ansible-playbook não encontrado!"
        echo ""
        echo "Verifique a instalação do Ansible no CloudShell."
        exit 1
    fi

fi

echo ""
echo "ANSIBLE:"
echo "$ANSIBLE_PLAYBOOK"
echo ""

# ============================================================
# OBTENDO NODES
# ============================================================

# O filtro aceita as tres formas que o ip_externo ja teve: string,
# lista e lista aninhada. Isso importa na transicao -- o state
# existente so passa a devolver a forma nova no proximo apply.
LER_IPS='if type=="string" then . else (.. | strings) end'

mapfile -t IPS < <(
    terraform output -json ip_externo 2>/dev/null |
    jq -r "$LER_IPS" |
    grep -v '^[[:space:]]*$'
)

QTD_NODES=${#IPS[@]}

if [ "$QTD_NODES" -eq 0 ]; then
    echo "❌ Erro: Nenhum IP encontrado no output do Terraform."
    exit 1
fi

WORKER_NODES=$((QTD_NODES - 1))

T_INICIO=$(date +%s)

echo "Quantidade de Nodes: $QTD_NODES"
echo ""

# ============================================================
# INVENTÁRIO ANSIBLE
# ============================================================

# O inventario e gravado fora do clone deste repositorio quando o
# fiaplab.sh informa FIAPLAB_INVENTORY (aponta para /tmp/fiap/inventory).
# O default preserva o comportamento antigo para quem roda o script
# direto, na mao.
INV="${FIAPLAB_INVENTORY:-inv.hosts}"

mkdir -p "$(dirname "$INV")"

echo '[nodes]' > "$INV"

for N in $(seq 0 "$WORKER_NODES"); do
    NODE="${IPS[$N]}"
    # Hostname = Name tag COMPLETO da AWS (o nome que aparece na tela,
    # ex.: fiaplab-1-<sufixo>). O ansible_hostname.yml aplica este
    # inventory_hostname como hostname, entao a VM fica com o nome
    # identico ao do tag. Consulta pelo IP publico.
    NAME=$(aws ec2 describe-instances \
        --filters "Name=ip-address,Values=$NODE" \
                  "Name=instance-state-name,Values=running" \
        --query 'Reservations[].Instances[].[Tags[?Key==`Name`]|[0].Value]' \
        --output text 2>/dev/null | head -1)

    # Fallback 1-based se a consulta nao retornar. N comeca em 0 porque
    # indexa IPS; o nome comeca em 1 para casar com a tag Name do main.tf
    # (count.index + 1) e com o que o CloudShell exibe.
    if [ -z "$NAME" ] || [ "$NAME" = "None" ]; then
        NAME="fiaplab-$((N + 1))"
    fi

    echo "$NAME ansible_ssh_host=$NODE" >> "$INV"
done

echo "Inventário:"
cat "$INV"
echo ""

# ============================================================
# SCP
#
# Cada ssh/scp tem o codigo de retorno verificado: sem isso, uma
# falha ao copiar credenciais ou a chave so aparecia muito depois,
# como um erro incompreensivel no meio de um playbook.
# ============================================================

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o LogLevel=error)
CHAVE="$HOME/environment/labsuser.pem"

# A credencial da VM passa a vir do instance profile (ver
# var.instance_profile no terraform), entao o arquivo do CloudShell nao e
# mais copiado nem exigido aqui.
REGIAO="${AWS_DEFAULT_REGION:-${AWS_REGION:-us-east-1}}"

if [ ! -f "$CHAVE" ]; then
    echo "❌ Chave SSH não encontrada: $CHAVE"
    exit 1
fi

echo ""
echo "============================================================"
echo "        COPIANDO ARQUIVOS PARA A EC2"
echo "============================================================"
echo ""

falhar() {
    echo ""
    echo "❌ $1"
    echo ""
    exit 1
}

# ============================================================
# HEARTBEAT
#
# O Ansible nao imprime nada durante uma task longa, entao "lento" e
# "morto" ficam indistinguiveis. Foi o que custou mais tempo aqui: o
# openjdk/maven baixando e o dpkg desempacotando 80+ pacotes pareciam
# um travamento identico ao do mirror quebrado. Este amostrador roda em
# paralelo a cada etapa e mostra o que o no esta realmente fazendo.
# ============================================================

HB_PID=""

heartbeat_inicia() {

    local NODE="$1"
    local ETAPA="$2"

    (
        while true; do

            sleep 30

            INFO=$(ssh "${SSH_OPTS[@]}" -i "$CHAVE" ubuntu@"$NODE" '
                if pgrep -x apt-get >/dev/null 2>&1; then
                    PROC=apt-get
                elif pgrep -x dpkg >/dev/null 2>&1; then
                    PROC=dpkg
                else
                    PROC=-
                fi
                BAIXANDO=$(sudo du -sb /var/cache/apt/archives/partial 2>/dev/null | cut -f1)
                ULTIMO=$(sudo tail -n 1 /var/log/apt/term.log 2>/dev/null | tr -d "\r" | cut -c1-70)
                echo "proc=$PROC baixado=${BAIXANDO:-0}B | $ULTIMO"
            ' 2>/dev/null)

            [ -n "$INFO" ] && echo "      ⏱  [$ETAPA] $INFO"

        done
    ) &

    HB_PID=$!
}

heartbeat_para() {

    [ -n "$HB_PID" ] || return 0

    kill "$HB_PID" 2>/dev/null
    wait "$HB_PID" 2>/dev/null

    HB_PID=""
}

resumo_tempos() {

    local T_TOTAL=$(( $(date +%s) - T_INICIO ))
    local D

    echo ""
    echo "============================================================"
    echo "        TEMPOS (para dimensionar os tetos)"
    echo "============================================================"
    printf "   %-24s %6ss\n" "preparação" "${T_PREPARO:-0}"

    for D in "${DURACOES[@]}"; do
        printf "   %-24s %6ss\n" "${D%%:*}" "${D##*:}"
    done

    printf "   %-24s %6ss\n" "TOTAL" "$T_TOTAL"
}

# Sem isto um Ctrl+C deixaria o amostrador orfao rodando em background.
trap 'heartbeat_para; exit 130' INT TERM

for N in $(seq 0 "$WORKER_NODES"); do

    NODE="${IPS[$N]}"

    echo "Sincronizando repositório Git em $NODE..."

    ssh "${SSH_OPTS[@]}" -i "$CHAVE" ubuntu@"$NODE" \
        "mkdir -p /home/ubuntu/environment /home/ubuntu/.aws" \
        || falhar "Não foi possível conectar em $NODE."

    # VM efemera recem-criada: nos primeiros minutos de boot o cloud-init,
    # o apt-daily e o unattended-upgrades seguram o lock do apt/dpkg. Sem
    # esperar, o primeiro "apt install" dos playbooks (utils, docker) fica
    # travado repetindo em silencio. Aqui bloqueamos ate o boot concluir e
    # o lock ser liberado -- e o que o ambiente do Cloud9 nao precisa por
    # ja estar ligado ha tempo.
    echo "Aguardando cloud-init/unattended-upgrades liberar o apt em $NODE..."
    ssh "${SSH_OPTS[@]}" -i "$CHAVE" ubuntu@"$NODE" 'bash -s' <<'REMOTO' \
        || falhar "Boot de $NODE nao concluiu no prazo (lock do apt preso)."
# Os dois tetos abaixo sao o ponto: uma espera sem limite apenas troca
# "apt travado" por "ajustar.sh travado", que e exatamente o defeito que
# viemos corrigir. A versao anterior prometia "Timeout" na mensagem de
# erro mas tinha um while infinito.
#
# 3 min em cada um, nao 10: isto e um lab de aula, e uma VM que nao
# termina o boot nesse prazo esta doente -- melhor falhar cedo e o aluno
# reexecutar do que consumir metade da aula esperando.
timeout 180 cloud-init status --wait >/dev/null 2>&1 || true

N=0

while sudo fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock >/dev/null 2>&1; do

    N=$((N + 1))

    if [ "$N" -gt 36 ]; then
        echo "   ❌ lock do apt/dpkg nao liberou em 3 min"
        exit 1
    fi

    # Um sinal de vida a cada minuto, para a espera nao parecer travamento.
    if [ $((N % 12)) -eq 0 ]; then
        echo "   ... ainda aguardando o lock do apt ($((N * 5))s)"
    fi

    sleep 5
done
REMOTO

    # O mirror do apt e escolhido testando cada candidato, nao fixado:
    # fixar um so trocaria um ponto unico de falha por outro. O teste de
    # aceitacao e o proprio apt-get update sob limite de parede, porque
    # sondar por fora nao reproduz o defeito -- o mirror regional chegou
    # a passar num curl pequeno e travar no update completo em seguida.
    echo "Escolhendo mirror do apt em $NODE..."
    ssh "${SSH_OPTS[@]}" -i "$CHAVE" ubuntu@"$NODE" 'bash -s' <<'REMOTO' \
        || falhar "Não foi possível preparar o apt (mirror/listas) em $NODE."
set -u

# Um Ctrl+C no CloudShell mata o Ansible, mas nao o apt-get que ficou
# rodando no no. Esse zumbi nao segura o lock do dpkg (entao passa pela
# espera acima), mas briga com o rm das listas mais abaixo. Limpamos
# restos antes de comecar.
#
# -x casa o nome exato do processo. Com -f o padrao casaria a linha de
# comando deste proprio script -- que roda como bash -c com o texto
# inteiro -- e o script se mataria.
sudo pkill -9 -x apt-get 2>/dev/null || true
sudo pkill -9 -x http 2>/dev/null || true
sudo pkill -9 -x store 2>/dev/null || true
sudo pkill -9 -x gpgv 2>/dev/null || true
sleep 1

# Ordem definida por observacao, nao por teoria: o us-east-1.ec2 travou
# o apt-get update de forma reproduzivel a partir desta VPC (Ign: nos
# indices e stall ate o limite de parede), enquanto o archive.ubuntu.com
# baixou 15 MB em 0,35s. O regional seria o mais rapido e sem egress
# quando saudavel, entao fica como ultimo recurso em vez de sair da
# lista -- mas nao vale gastar 2 min de cada execucao tentando ele
# primeiro.
MIRRORS="
http://archive.ubuntu.com/ubuntu
http://br.archive.ubuntu.com/ubuntu
http://us-east-1.ec2.archive.ubuntu.com/ubuntu
"

# Acquire::Timeout sozinho nao protege. Observado no no travado: o
# metodo http ficava em CLOSE-WAIT (servidor fechou, apt nunca
# percebeu) com a transferencia parada de vez -- o du de
# /var/lib/apt/lists/partial nao mexia um byte em 53s. Nesse estado o
# apt nao esta esperando um read que expira, entao o timeout dele nunca
# dispara; so um limite de parede (timeout -k) corta.
printf 'Acquire::http::Timeout "20";\nAcquire::https::Timeout "20";\nAcquire::Retries "3";\n' \
    | sudo tee /etc/apt/apt.conf.d/99fiap-timeout >/dev/null

# O teste de aceitacao do mirror e o proprio apt-get update, nao uma
# sondagem por fora: o mirror regional ja passou num curl pequeno e
# travou no update completo logo em seguida. Se o update nao terminar
# no prazo, o mirror cai e tentamos o proximo.
#
# Limpar /var/lib/apt/lists a cada tentativa importa duas vezes: descarta
# indices parciais do mirror anterior e, como os playbooks usam
# cache_valid_time, garante que eles nao reaproveitem um cache furado
# (o que dava "held broken packages" em pacotes que existem).
ESCOLHIDO=""

for M in $MIRRORS; do
    echo "   Testando mirror: $M"

    sudo sed -i -E "s#http://[^ ]*archive\.ubuntu\.com/ubuntu#$M#g" \
        /etc/apt/sources.list.d/ubuntu.sources /etc/apt/sources.list 2>/dev/null || true

    sudo rm -rf /var/lib/apt/lists/*

    # 60s por candidato: o mirror saudavel conclui o update bem antes
    # disso, e com o bom em primeiro lugar o caso tipico e uma tentativa
    # so. Os tres candidatos no pior caso somam 3 min, nao 6,5.
    if sudo timeout -k 10 60 apt-get update -qq; then
        ESCOLHIDO="$M"
        echo "   ✅ mirror OK (apt-get update concluido): $M"
        break
    fi

    echo "   ⚠️  mirror travou ou falhou no update: $M"
done

if [ -z "$ESCOLHIDO" ]; then
    echo "   ❌ nenhum mirror concluiu o apt-get update"
    exit 1
fi
REMOTO

    ssh "${SSH_OPTS[@]}" -i "$CHAVE" ubuntu@"$NODE" \
        "if [ -d '/home/ubuntu/environment/config/.git' ]; then
            cd /home/ubuntu/environment/config && git pull --ff-only;
         else
            git clone https://github.com/tonanuvem/config /home/ubuntu/environment/config;
         fi" \
        || falhar "Não foi possível sincronizar o repositório config em $NODE."

    # So a regiao: a credencial vem do instance profile, via IMDS. Sem
    # este arquivo o CLI exigiria --region em todo comando, porque antes
    # quem o escrevia era o passo de credenciais do CloudShell.
    printf '[default]\nregion = %s\noutput = json\n' "$REGIAO" \
        | ssh "${SSH_OPTS[@]}" -i "$CHAVE" ubuntu@"$NODE" \
            "cat > /home/ubuntu/.aws/config && chmod 600 /home/ubuntu/.aws/config" \
        || falhar "Não foi possível configurar a região AWS em $NODE."

    echo "✅ Repositório e região AWS ($REGIAO) configurados em $NODE"
    echo ""

    echo "Copiando labsuser.pem para $NODE..."

    # Garante permissao de escrita no arquivo antigo antes de sobrescrever.
    ssh "${SSH_OPTS[@]}" -i "$CHAVE" ubuntu@"$NODE" \
        "test -f /home/ubuntu/environment/labsuser.pem && chmod 600 /home/ubuntu/environment/labsuser.pem || true"

    scp -q "${SSH_OPTS[@]}" -i "$CHAVE" \
        "$CHAVE" \
        ubuntu@"$NODE":/home/ubuntu/environment/labsuser.pem \
        || falhar "Não foi possível copiar a chave SSH para $NODE."

    ssh "${SSH_OPTS[@]}" -i "$CHAVE" ubuntu@"$NODE" \
        "chmod 400 /home/ubuntu/environment/labsuser.pem" \
        || falhar "Não foi possível proteger a chave SSH em $NODE."

    echo "✅ labsuser.pem copiado com sucesso para $NODE"
    echo ""
done

T_PREPARO=$(( $(date +%s) - T_INICIO ))
echo "⏱  preparação (mirror, git, credenciais): ${T_PREPARO}s"

# ============================================================
# ANSIBLE
#
# Os playbooks rodam em sequencia e cada um tem o codigo de retorno
# verificado. Antes, os 7 eram invocados soltos e o exit code do
# script era apenas o do ultimo (code_server): uma falha em k8s ou
# docker passava como sucesso para o criar.sh.
# ============================================================

# "terraform" vem da main: instala terraform/ansible/awscli no proprio
# no antes do docker, adicionado independente deste trabalho de
# ajustar.sh. Preservado aqui na mesma posicao (apos utils, antes do
# docker) em vez de chamada solta, para caber no loop com heartbeat e
# timing que todas as outras etapas ja tem.
PLAYBOOKS=(
    hostname
    desligamento
    utils
    terraform
    docker
    k8s
    dev_java
    dev_node
    code_server_ubuntu
)

# Com argumentos, roda SO as etapas pedidas (na ordem dada):
#
#     bash ajustar.sh dev_java code_server_ubuntu
#
# E o que resolve uma falha isolada -- antes, reaplicar a etapa que
# caiu por rede obrigava a repetir as nove, ~5 minutos de aula.
if [ "$#" -gt 0 ]; then
    PLAYBOOKS=("$@")
    echo ""
    echo "Etapas selecionadas: $*"
fi

TOTAL="${#PLAYBOOKS[@]}"

# FIAPLAB_LIMIT: roda as etapas so no host indicado (--limit do
# ansible-playbook). E o que o refazer-vm.sh do repo cloudshell usa
# depois de recriar UMA VM do lote: a VM nova sobe limpa e precisa das
# nove etapas, enquanto as outras do lote ja estao prontas e nao devem
# ser mexidas. O nome vem da tag Name, que e o inventory_hostname
# montado acima. Vazio = todas, como sempre.
LIMITE=()

if [ -n "$FIAPLAB_LIMIT" ]; then
    LIMITE=(--limit "$FIAPLAB_LIMIT")
    echo ""
    echo "Limitado a: $FIAPLAB_LIMIT"
fi

# Etapas que falharam, para o resumo do fim. O loop nao aborta mais na
# primeira falha: as etapas sao independentes entre si (java, node, k8s,
# docker) e a causa tipica e passageira -- mirror fora do ar, handshake
# TLS estourado no download do Maven. Abortar ali deixava o code-server
# (ultima etapa, a que o aluno usa) sem instalar por causa de um
# download que nada tem a ver com ele.
#
# Com FIAPLAB_PARAR_NO_ERRO=1 volta o comportamento antigo.
FALHAS=()

# Guarda "nome:segundos" por etapa. O objetivo e dimensionar os tetos
# (async, sobretudo) a partir de medicao, em vez de palpite: hoje o
# async esta folgado justamente por nao sabermos o tempo real.
DURACOES=()

echo ""
echo "============================================================"
echo "        AJUSTANDO VIA ANSIBLE ($TOTAL etapas)"
echo "============================================================"
echo ""

for I in "${!PLAYBOOKS[@]}"; do

    NOME="${PLAYBOOKS[$I]}"
    ARQUIVO="$HOME/environment/config/ansible/ansible_${NOME}.yml"

    echo "------------------------------------------------------------"
    echo " Etapa $((I + 1))/$TOTAL : $NOME"
    echo "------------------------------------------------------------"

    if [ ! -f "$ARQUIVO" ]; then
        echo ""
        echo "❌ Playbook não encontrado:"
        echo "   $ARQUIVO"
        echo ""
        FALHAS+=("$NOME")
        continue
    fi

    # Amostra sempre o primeiro no: e suficiente para diferenciar uma
    # etapa lenta de uma travada, sem multiplicar SSH por node.
    heartbeat_inicia "${IPS[0]}" "$NOME"

    T_ETAPA=$(date +%s)

    "$ANSIBLE_PLAYBOOK" "$ARQUIVO" \
        --inventory "$INV" \
        "${LIMITE[@]}" \
        -u ubuntu \
        --key-file ~/environment/labsuser.pem

    RC=$?

    heartbeat_para

    D_ETAPA=$(( $(date +%s) - T_ETAPA ))
    DURACOES+=("$NOME:$D_ETAPA")
    echo "⏱  etapa '$NOME' levou ${D_ETAPA}s"

    if [ "$RC" -ne 0 ]; then

        FALHAS+=("$NOME")

        echo ""
        echo "============================================================"
        echo " ❌ FALHA NA ETAPA: $NOME"
        echo "============================================================"
        echo ""

        if [ -n "$FIAPLAB_PARAR_NO_ERRO" ]; then
            echo "FIAPLAB_PARAR_NO_ERRO=1: interrompendo aqui."
            echo ""

            # Numa rodada de medicao a falha e justamente quando os
            # tempos mais interessam, entao o resumo sai aqui tambem.
            resumo_tempos

            exit "$RC"
        fi

        if [ "$((I + 1))" -lt "$TOTAL" ]; then
            echo "O erro está acima. Seguindo para a próxima etapa -- as"
            echo "demais não dependem desta; o resumo no fim lista o que"
            echo "falhou e como reaplicar só isso."
        else
            echo "O erro está acima; era a última etapa. O resumo abaixo"
            echo "diz como reaplicar só o que falhou."
        fi
    fi

    echo ""
done

# Na cadeia de resolucao do AWS SDK o arquivo ~/.aws/credentials vem ANTES
# do IMDS -- mas NAO e "qualquer arquivo" que mascara o instance profile.
# Medido numa VM viva com o perfil anexado (2026-11-29, instancia
# i-092983f71433e8ea7), conferindo o Arn de sts get-caller-identity:
#
#   sem arquivo                       role funciona
#   arquivo VAZIO (0 bytes)           role funciona
#   so a secao [default], sem chave   role funciona
#   access_key sem secret_access_key  "Partial credentials found in
#                                     shared-credentials-file" -- quebra tudo
#
# Ou seja, o touch que a etapa "utils" faz NAO atrapalha: sem chave no
# arquivo, o botocore nao acha credencial ali, segue a cadeia e cai no IMDS.
# Quem mascara e arquivo COM chave, de duas formas:
#
#   parcial     PartialCredentials, e nem a role salva;
#   completa    mas expirada -> ExpiredToken, e o SDK NAO volta para o IMDS.
#               Foi o que aconteceu no code-server anterior, no mesmo dia: a
#               credencial copiada do CloudShell venceu e todo comando da aws
#               passou a dar ExpiredToken, com o perfil disponivel ao lado.
#
# Entao esta limpeza continua necessaria, pelo motivo certo: ela remove a
# SOBRA DO FLUXO ANTIGO, nao o arquivo vazio. E vale como aviso operacional,
# porque colar credencial nesse arquivo depois volta a mascarar a role e o
# lab volta a expirar, mesmo com o perfil anexado.
#
# Roda depois do loop porque a etapa utils recria o arquivo (vazio).
if [ -n "${IPS[0]:-}" ]; then

    echo ""
    echo "Garantindo que nada sombreie o instance profile..."

    # Remover o arquivo SO SE o IMDS tiver uma role para substitui-lo.
    # Numa VM criada antes desta mudanca -- ou com instance_profile = "" --
    # nao ha perfil anexado, e remover a credencial estatica deixaria a VM
    # sem credencial nenhuma: o sintoma e "NoCredentials" no primeiro
    # comando da aws. Perder o acesso e pior que ter credencial que expira,
    # entao nesse caso o arquivo fica e o script avisa o que fazer.
    for N in $(seq 0 "$WORKER_NODES"); do
        ROLE=$(ssh "${SSH_OPTS[@]}" -i "$CHAVE" ubuntu@"${IPS[$N]}" 'bash -s' 2>/dev/null <<'EOF'
TOKEN=$(curl -s -m 5 -X PUT http://169.254.169.254/latest/api/token \
    -H "X-aws-ec2-metadata-token-ttl-seconds: 60" 2>/dev/null) || true
curl -s -m 5 -f -H "X-aws-ec2-metadata-token: $TOKEN" \
    http://169.254.169.254/latest/meta-data/iam/security-credentials/ 2>/dev/null || true
EOF
        )

        if [ -n "$ROLE" ]; then
            ssh "${SSH_OPTS[@]}" -i "$CHAVE" ubuntu@"${IPS[$N]}" \
                "rm -f /home/ubuntu/.aws/credentials" 2>/dev/null \
                && echo "   ✅ ${IPS[$N]}: usando o perfil $ROLE pelo IMDS; credencial estatica removida" \
                || echo "   ⚠️  ${IPS[$N]}: nao foi possivel remover (verifique manualmente)"
        else
            echo "   ⚠️  ${IPS[$N]}: sem instance profile anexado -- credencial estatica MANTIDA"
            echo "      (a VM continua funcionando, mas a credencial expira na sessao do lab)"
            echo "      Para anexar o perfil nesta VM, sem recriar:"
            echo "         aws ec2 associate-iam-instance-profile \\"
            echo "           --instance-id <id> --iam-instance-profile Name=LabInstanceProfile"
        fi
    done
fi

resumo_tempos

if [ "${#FALHAS[@]}" -gt 0 ]; then

    echo ""
    echo "============================================================"
    echo "        ⚠️  LAB CONFIGURADO PARCIALMENTE"
    echo "============================================================"
    echo ""
    echo "Etapas com erro (${#FALHAS[@]} de $TOTAL):"
    echo ""

    for NOME in "${FALHAS[@]}"; do
        echo "   ❌ $NOME"
    done

    echo ""
    echo "As outras etapas foram aplicadas. Para reaplicar só as que"
    echo "falharam (a causa costuma ser rede, e na segunda passa):"
    echo ""
    echo "   bash ~/environment/config/ubuntu-vm/ajustar.sh ${FALHAS[*]}"
    echo ""
    echo "Ou reaplique tudo pelo menu:  1) Criar infraestrutura"
    echo ""

    exit 1
fi

echo ""
echo "============================================================"
echo "        ✅ LAB CONFIGURADO"
echo "============================================================"
echo ""
