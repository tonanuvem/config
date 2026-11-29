# config

Scripts para preparar e rodar os LABS no AWS Academy.

## Qual pasta usar

Cada pasta é um laboratório completo e independente, com o mesmo contrato:
`iniciar.sh` sobe, `ajustar.sh` reaplica o Ansible, `conectar.sh` entra,
`destruir.sh` derruba. O que muda é o que sobe.

| pasta | o que sobe | quando usar |
| :--- | :--- | :--- |
| [`genai/`](genai/) | 7 × `r5.large`, kubeadm, `/models` em EBS | **inferência distribuída de LLM em CPU** — o lab com medições; tem [README próprio](genai/README.md) |
| [`shift/`](shift/) | 4 × `t2.large`, kubeadm | lab de Kubernetes de uso geral |
| [`cluster/`](cluster/) | 3 EC2 | alta disponibilidade e cluster |
| [`eks/`](eks/) | EKS gerenciado | lab do EKS — ver o [README](eks/README.md) antes; rendeu 40 commits de atrito neste ambiente |
| [`minikube/`](minikube/) | 1 EC2 com minikube | k8s de nó único |
| [`ubuntu-vm/`](ubuntu-vm/), [`aws-vm/`](aws-vm/), [`vm-fiap/`](vm-fiap/) | 1 VM | code-server, dev, aulas de VM |
| [`azure-cluster/`](azure-cluster/), [`azure-vm/`](azure-vm/) | Azure | equivalentes fora da AWS |
| [`ansible/`](ansible/) | — | os playbooks que todos os fluxos acima reaproveitam |
| [`docker/`](docker/) | — | imagens e compose usados nos labs |

Dois scripts na raiz valem para qualquer pasta:

- [`amazon-q-install.sh`](amazon-q-install.sh) — instala e configura o Amazon Q
  CLI; é baixado por `wget` pelo `ansible_utils.yml`, por isso tem de ser
  auto-contido.
- [`limpar-q-ssh.sh`](limpar-q-ssh.sh) — desfaz a integração de SSH do Amazon Q,
  que deixa o `~/.ssh/config` com 0664 (o ssh recusa o arquivo e **nada sai da
  máquina**) e faz cada conexão imprimir `error: Q_PARENT env variable not
  set`, inclusive no meio da saída do Ansible e do `kubeadm join`. Idempotente,
  já chamado pelo `ajustar.sh` e por uma task do `ansible_utils.yml`.

---
O pacote de cloud-init configura aspectos específicos de uma nova instância.

1) Preparação:
> nano ~/.aws/credentials <br>
> inserir credenciais <br>
> executar o comando em sua maquina local: ssh-keygen -y -f ./labsuser.pem > public_key.pem <br>

> git clone  <br>
> pegar o conteudo do arquivo e inserir no public_key.pem.  <br>
---
2) Execução
> cd ec2-instance  <br>
> terraform init  <br>
> terraform plan  <br>
> terraform apply  <br>
---
3) Conectar 
> ssh -i "labsuser.pem" ubuntu@ip <br>
> cat /var/log/cloud-init-output.log > script_init.log <br>
<br><br>
O arquivo de log de saída de cloud-init (/var/log/cloud-init-output.log) captura a saída do console para facilitar a depuração de seus scripts após uma execução se a instância não se comportar da maneira desejada.
<br><br>
Quando um script de dados do usuário é processado, ele é copiado para /var/lib/cloud/instances/instance-id/ e executado a partir desse diretório.
<br><br>
---
4) Comandos linux para verificar a utilização de componentes (ex: memória, cpu e disco) 

Habilitar ccat
> alias cat='/usr/local/bin/ccat --bg=dark'

Utilização de cpu
> htop

Utilização de memória
> free -mh

Espaço em disco
> df -h

Pastas que ocupam mais espaços na raiz /
> sudo du -cha --max-depth=1 / | grep -E "M|G"
---
Fontes:

> https://github.com/akskap/esk8s
<br>> https://github.com/terraform-providers/terraform-provider-aws/tree/master/examples/two-tier
<br>> https://github.com/heap/terraform-ebs-attachmentizer
<br>> https://github.com/terraform-aws-modules

Pesquisa e substituição de textos em arquivos:
> grep -Ril "config-ubuntu" .

> grep -rli 'config-ubuntu' * | xargs -i@ sed -i 's/config-ubuntu/config/g' @  

Ansible
> ansible --inventory-file ~/environment/hosts -u ec2-user --key-file ~/environment/labsuser.pem all -m ping 

> ansible-playbook ansible.yml --inventory-file ~/environment/hosts -u ec2-user --key-file ~/environment/labsuser.pem

# Definir uma versao especifica: kubectl kubeadm kubelet

> ansible-playbook ~/environment/config/ansible/k8s_version_install.yaml  --extra-vars "versao=1.20.1" --inventory hosts -u ec2-user --key-file ~/environment/labsuser.pem
