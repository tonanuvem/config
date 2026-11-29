# Cronometragem das fases, para medir a subida do zero. Se o cronometro.sh
# nao estiver presente, cron_fase vira no-op e NADA aqui muda: a provisao nao
# pode falhar por causa de instrumentacao.
if [ -f "$(dirname "$0")/cronometro.sh" ]; then
  . "$(dirname "$0")/cronometro.sh"
fi
if ! command -v cron_fase >/dev/null 2>&1; then
  cron_inicio() { :; }
  cron_fase() { :; }
  cron_resumo() { :; }
fi

cron_inicio infra

terraform init
cron_fase terraform_init
terraform plan
cron_fase terraform_plan
terraform apply -auto-approve
cron_fase terraform_apply
echo ""
echo " Iniciando configurações: "
MASTER=$(terraform output -json ip_externo | jq .[] | jq .[0] | sed 's/"//g')
QTD_NODES=$(terraform output -json ip_externo | jq '.[] | length')
WORKER_NODES=$(expr $QTD_NODES - 1)

echo "   Tipo de instancia : $(terraform output -raw tipo_instancia)"
echo "   Zona              : $(terraform output -raw zona)"
echo ""

# Aguardando Master
echo "   Aguardando Master com IP = $MASTER: "
while [ $(ssh -q -oStrictHostKeyChecking=no -i ~/environment/labsuser.pem ec2-user@$MASTER "echo CONECTADO" | grep CONECTADO | wc -l) != '1' ]; do { printf .; sleep 1; } done
echo "   Conectado ao MASTER"
cron_fase espera_ssh_master

# Aguardando Nodes
for N in $(seq 1 $WORKER_NODES); do
    NODE=$(terraform output -json ip_externo | jq .[] | jq .[$N] | sed 's/"//g')
    echo "   Aguardando Node $N com IP = $NODE: "
    while [ $(ssh -q -oStrictHostKeyChecking=no -i ~/environment/labsuser.pem ec2-user@$NODE "echo CONECTADO" | grep CONECTADO | wc -l) != '1' ]; do { printf .; sleep 1; } done
    echo "   Conectado ao Node $N"
done
cron_fase espera_ssh_workers

echo ""
echo "---"
echo "   Realizando ajustes (usando o Ansible): "
sh ajustar.sh
cron_fase ansible
cron_resumo

echo ""
echo " Nodes (VMs) iniciados e configurados"
echo ""
echo "   OBS: Caso alguma das tarefas anteriores tenha obtido FAILED, executar: sh ajustar.sh"
echo "   Em seguida, criar o cluster: sh k8s_create_cluster.sh"
echo ""
