# genai — cluster para inferência distribuída de LLM em CPU

Infraestrutura do projeto descrito em
[`k8s-exemplos/llm/DESCRICAO.md`](https://github.com/tonanuvem/k8s-exemplos/blob/master/llm/DESCRICAO.md):
unir a RAM de vários nós para rodar modelos que não cabem em uma máquina só.

Mesmos moldes do `shift/` — mesmo fluxo, mesmos playbooks de base — mas com os
parâmetros derivados de medições no lab, não de hábito.

## Fluxo

```bash
sh iniciar.sh              # terraform apply + ansible (chama ajustar.sh)
sh k8s_create_cluster.sh   # kubeadm init/join, weave, local-path, metrics-server
sh conectar.sh             # ssh no master
sh node_conectar.sh 2      # ssh no worker 2
sh no_extra.sh             # acrescentar UM no ao cluster que ja esta no ar
sh ajustar.sh              # reaplicar so o ansible, sem tocar no cluster
sh destruir.sh             # terraform destroy
```

**`k8s_create_cluster.sh` nunca roda duas vezes.** Ele faz `kubeadm init`, que
destroi o cluster existente. Para crescer, `no_extra.sh`; para reconfigurar os
nos, `ajustar.sh` — e nem este, enquanto houver medicao em andamento, porque o
`ansible_docker.yml` reinicia o Docker sem perguntar.

## O que muda em relação ao `shift/`, e por quê

| | `shift/` | `genai/` | Motivo |
| :--- | :--- | :--- | :--- |
| Tipo | `t2.large` | **`r5.large`** | t2 é burstável: ~40 min de CPU plena e cai para 60% de baseline, o que destrói a reprodutibilidade. r5.large tem **16 GiB** — o dobro de RAM pelo mesmo nº de vCPU, e RAM é o gargalo aqui. |
| Nós | 4 (1+3) | **7 (1+6)** | Começou em 6: 4 workers viram ranks (4 = 2², exigência do `distributed-llama`) e 1 hospeda n8n/LangGraph/Prometheus, fora dos ranks para não contaminar a medição. O 7º entrou depois, por medição: o `gpt-oss-120b` tem 59,03 GiB e **precisa de 6 ranks**, não 5 — ver a Fase H. Com o code-server, são 8 das 9 instâncias da conta. |
| Disco | 50 GB raiz + 50 GB **não montado** | 40 GB raiz + **/models** | O `xvdb` do shift nunca é formatado nem montado: 50 GB ociosos por nó. Aqui ele vira `/models`, grande (80 GB) nos nós listados em `indices_disco_modelos` — hoje `[5, 6]`, o nó de aplicação e o nó do `gpt-oss` — e um volume de rascunho nos demais. |
| IAM | nenhum | **`LabInstanceProfile`** | Dá acesso a S3 para cachear os GGUF entre sessões, e credenciais que se renovam sozinhas — as copiadas à mão expiram no meio do trabalho. |
| `user_data` | `../preparar.sh` | nenhum | Aquele script configura a VM do lab, não os nós: só dá `exit` no cloud-init. Some junto a última referência ao provider `hashicorp/template`, arquivado. |
| ICMP | fechado | **aberto no VPC** | Sem ele não dá para usar `ping` entre nós — justamente o diagnóstico da rede, que é o gargalo do projeto. |
| MTU do weave | 1376 (padrão) | **8916** | O host tem 9001 (jumbo frames). MTU baixo é taxa de encapsulamento pura num workload limitado por rede. |
| weave-scope | instalado | **removido** | A GUI consome 14–48 milicores e ~46 MiB em **cada** nó. Em nó de 2 vCPU é até 2,4% de um core competindo com o benchmark. |
| metrics-server | ausente | **instalado** | Destrava `kubectl top`, que é o KPI de infraestrutura mais barato do plano. |
| Playbook de storage | — | `ansible_genai_storage.yml` | Monta `/models` e ajusta o TCP. |

## Ansible: o que foi reaproveitado e o que é novo

Os cinco playbooks de base entram **sem nenhuma mudança**:

| Playbook | Papel |
| :--- | :--- |
| `ansible_hostname.yml` | nomes dos nós |
| `ansible_hosts.yml` | `/etc/hosts` |
| `ansible_utils.yml` | utilitários, repo do k8s 1.37 |
| `ansible_docker.yml` | Docker + plugins compose e buildx |
| `ansible_k8s.yml` | kubelet, kubeadm, containerd com `SystemdCgroup` |

**Um playbook novo**, `ansible/ansible_genai_storage.yml`, para as duas coisas
que nenhum deles faz: montar `/models` e afrouxar o TCP para tráfego em
rajadas. Ele detecta o dispositivo em vez de chutar, porque o nome muda com a
família — `/dev/xvdb` em Xen (t2), `/dev/nvme1n1` em Nitro (r5, m6i, c5n).

O `k8s_storage_helm_wordpress.yml`, que o `shift/ajustar.sh` chama, **não entra**:
é do lab de volumes e não tem relação com inferência.

## Limites do ambiente que moldaram estas escolhas

Validados por `dry-run` na conta; detalhes em
[`k8s-exemplos/llm/AWSACADEMY-RESTRICOES.md`](https://github.com/tonanuvem/k8s-exemplos/blob/master/llm/AWSACADEMY-RESTRICOES.md).

- Teto de instância é **`.large`**; todo `xlarge` recebe *explicit deny*, e
  passar do teto não dá erro no launch — a instância é terminada depois.
- **9 instâncias** na conta inteira e **32 vCPU**. Com `.large` = 2 vCPU, o
  limite de 9 aperta primeiro. A VM do code-server já ocupa 1.
- **Todo tipo permitido tem 2 vCPU.** Capacidade de CPU só cresce por nº de nós.
- EBS: máximo 100 GB por volume, e **EBS de instância parada continua faturando**.
- O lab **não é efêmero**: instâncias são paradas e reiniciadas, e o EBS
  sobrevive. Quem apaga os modelos é o `destruir.sh`.

## Retomando depois que a sessão do lab encerra

O Learner Lab **para** as instâncias no fim da sessão e as **reinicia** na
seguinte. O EBS sobrevive — inclusive os modelos em `/models` — mas **todo IP
público muda**, porque não há Elastic IP. Ao voltar:

```bash
cd ~/environment/config/genai
terraform refresh      # state ainda tem os IPs antigos
sh conectar.sh         # já usa o IP novo
```

O cluster em si volta inteiro, porque o `k8s_create_cluster.sh` fixa o
`--control-plane-endpoint` no **IP privado**, que é preservado no stop/start.
Antes a linha usava `$(curl checkip.amazonaws.com)` — o IP público — e com isso
o cluster se perdia a cada encerramento de sessão: o endpoint gravado no
kubeconfig e nos SANs do certificado do apiserver deixava de bater com a
máquina, e só um `kubeadm init` novo resolvia. O `shift/` tinha o mesmo defeito
e **já está corrigido da mesma forma**.

Para usar `kubectl` de fora do VPC, com o endpoint privado:

```bash
ssh -L 6443:localhost:6443 -i ~/environment/labsuser.pem ec2-user@<ip-publico-do-master>
```

## O que este cluster entregou

Oito fases medidas, 103 medições consolidadas. Os números e o método estão em
[`k8s-exemplos/llm/DESCRICAO.md`](https://github.com/tonanuvem/k8s-exemplos/blob/master/llm/DESCRICAO.md);
aqui ficam só os três resultados que justificam a infraestrutura:

| o que | configuração | medido |
| :--- | :--- | ---: |
| o modelo que **não cabe** em nenhuma máquina da conta | `gpt-oss-120b`, 59,03 GiB, 6 ranks PP | **1,94 tok/s** |
| o modelo de 17 GiB que não cabe em 1 nó | `Qwen3-30B-A3B`, 4 nós, TP | **5,79 tok/s** |
| atender uma sala de aula | 4 réplicas de `Qwen3-1,7B`, 1 por nó | **23,48 tok/s** agregados |

A leitura que importa para quem opera: **distribuir só compensa quando o
modelo não cabe.** Com `Qwen3-8B`, que cabe em um nó, quatro nós compram 5 a
9% de geração e pioram o prefill; com `gemma-4-12B`, distribuir é **pior em
todas as quatro medidas**. O cluster existe para alcançar modelo grande e para
somar réplicas, não para acelerar modelo pequeno.

## Operação: três armadilhas já pagas

**1. `k8s_create_cluster.sh` é de uso único.** Ele faz `kubeadm init`. Rodar de
novo num cluster vivo apaga o cluster. Para acrescentar nó, `no_extra.sh`, que
dá `terraform apply`, regenera o inventário, roda o ansible **só no nó novo**
(`--limit`) e por fim o `kubeadm join`. O `ansible_hosts.yml` está de fora de
propósito: ele precisa das hostvars de todos os hosts e é incompatível com o
`--limit`, então `/etc/hosts` não conhece o nó novo até o próximo `ajustar.sh`.
Quando o node6 entrou por esse caminho, os seis nós anteriores continuaram com
26 h de uptime e nenhuma medição foi perdida.

**2. O `ebs_block_device` não recria a instância — e também não muda de
tamanho.** Está medido: com Terraform v1.16.0 e provider `aws` v6.74.0, mover o
disco grande de índice ou trocar `volume_size` de 80 para 10 dá **"No
changes"** — o provider ignora a divergência depois da criação. O bloco está
deprecado na v6 em favor de `aws_ebs_volume` + `aws_volume_attachment`. Na
prática: **estes volumes são create-only.** Mudar `indices_disco_modelos` só
tem efeito em nó que ainda não existe, e por isso o valor `[5, 6]` virou
*default* no `variables.tf` em vez de um `-var` na linha de comando.

**3. A integração de SSH do Amazon Q quebra o ssh e suja todo log.** O
instalador do Q escreve um `Match all` + `Include` no `~/.ssh/config` com modo
0664; o ssh recusa o arquivo ("Bad owner or permissions") e o `Match exec`
imprime `error: Q_PARENT env variable not set` a cada conexão — no meio da
saída do ansible e do `kubeadm join`, onde parece falha do join. O
[`limpar-q-ssh.sh`](../limpar-q-ssh.sh) na raiz do repositório desfaz isso; ele
já é chamado pelo `ajustar.sh` (no code-server) e por uma task do
`ansible_utils.yml` (em cada nó), e pode ser rodado à mão em qualquer máquina.

## Destruir e subir do zero, medindo

A criação deste cluster **nunca tinha sido cronometrada**, porque ele foi
crescendo em cima de si mesmo: a Fase H acrescentou o node6 a um cluster que já
estava no ar, via `no_extra.sh`, e a subida original ficou sem registro. Depois
de um `destroy` a oportunidade aparece **uma vez só**.

**Medido em 29/11/2026, do zero, com a conta vazia:**

| etapa | fase | tempo |
| :--- | :--- | ---: |
| `infra` | `terraform_init` | 9 s |
| | `terraform_plan` | 6 s |
| | `terraform_apply` (7 × `r5.large`) | 33 s |
| | `espera_ssh_master` | 12 s |
| | `espera_ssh_workers` (6 nós) | 21 s |
| | **`ansible`** | **5 min 2 s** |
| | | **6 min 23 s** |
| `cluster` | `kubeadm_init` | 24 s |
| | `kubeconfig_e_token` | 1 s |
| | `weave` | 21 s |
| | `kubeadm_join_workers` (6) | 27 s |
| | `local_path` | 1 s |
| | `metrics_server` | 40 s |
| | `fila` | 7 s |
| | | **2 min 1 s** |
| | **subida do zero** | **8 min 24 s** |

Três coisas que esses números decidem:

- **o ansible é 302 s de 504 s, ou 60% da subida inteira.** É o único alvo que
  vale otimizar; o `terraform_apply` são 33 s e o `kubeadm` inteiro, 2 min.
- **a AWS não é o gargalo.** Criar sete `r5.large` levou 33 segundos, e esperar
  o SSH dos sete, outros 33. Quem demora é configurar, não provisionar.
- **o `metrics_server` custa mais que o `kubeadm_init`** (40 s contra 24 s), o
  que é desproporcional para uma dependência de conveniência -- mas ele é o KPI
  de infraestrutura mais barato do plano, então fica.

**E a regressão do Q_PARENT ficou provada nesta subida:** `grep -c Q_PARENT` no
log inteiro dos sete hosts deu **zero**. Antes da correção, cada `kubeadm join`
e cada conexão do ansible imprimia `error: Q_PARENT env variable not set`. Era
a única forma de provar — numa provisão do zero, não numa máquina já limpa à
mão. Todos os sete hosts fecharam com `failed=0 unreachable=0`.

Daí o [`cronometro.sh`](cronometro.sh), carregado pelo `iniciar.sh` e pelo
`k8s_create_cluster.sh`. Ele grava `~/cronometro-genai.csv` com início, fim e
duração de cada fase:

| etapa | fases |
| :--- | :--- |
| `infra` | `terraform_init`, `terraform_plan`, `terraform_apply`, `espera_ssh_master`, `espera_ssh_workers`, `ansible` |
| `cluster` | `kubeadm_init`, `kubeconfig_e_token`, `weave`, `kubeadm_join_workers`, `local_path`, `metrics_server`, `fila` |

Se o `cronometro.sh` não estiver presente, as funções viram no-op e os dois
scripts rodam exatamente como antes: **provisão não pode falhar por causa de
instrumentação.**

### Pré-voo: duas conferências antes do destroy

**1. A branch do checkout do code-server.** O state do terraform vive em
`~/environment/config/genai` **no code-server**, não na sua máquina. Se aquele
checkout não estiver em `main`, o `apply` recria o cluster **antigo** —
`quantidade = 6` e volume de modelos só no nó 0, sem o node6 e sem o segundo
volume. O `gpt-oss-120b` não roda nessa topologia.

```bash
cd ~/environment/config && git branch --show-current && git log --oneline -1
git pull        # se nao estiver em main
```

**2. Os modelos.** O `destruir.sh` avisa para conferir se os GGUF estão no S3
antes — mas **não existe bucket no terraform**: o cache em S3 é passo manual, e
se não foi feito, destruir significa rebaixar tudo. Para o plano das Fases I a N
são **77 GiB** (`gpt-oss-120b` 59,03 + `Qwen3-30B-A3B` 17,0 + `Qwen3-1.7B`
1,03). A última medição de download foi **7 min 53 s para 59,03 GiB** (~128
MB/s), o que põe o download novo em **10 a 11 min**. É barato — esquecer que
vai acontecer, não.

### Destruir

```bash
cd ~/environment/config/genai && sh destruir.sh
```

Vai junto: as 7 instâncias, VPC, subnet, security group e internet gateway, os
7 volumes raiz de 40 GB e os `ebs_block_device` (dois de 80 GB nos nós 5 e 6,
cinco de 10 GB), **com todo o conteúdo de `/models`**.

### Subir de volta, cronometrado

```bash
sh iniciar.sh                 # terraform, espera de ssh, ansible
sh k8s_create_cluster.sh      # kubeadm init/join, weave, local-path, metrics, fila
cat ~/cronometro-genai.csv
```

Esta é a **única** situação em que rodar o `k8s_create_cluster.sh` é seguro sem
pensar duas vezes: ele faz `kubeadm init` e, com cluster no ar, apaga o cluster.
Logo depois de um destroy, é exatamente o que se quer.

O tempo de **download** não entra no cronômetro desses dois scripts: ele é
medido pela [fila](fila/README.md), que já registra início, fim e duração de
cada tarefa em `~/fila/logs/<id>.log` — foi de lá que saiu o 7 min 53 s acima.

## O caminho da AMI: o que vale assar, e o que nao assa

Validado na conta em 29/11/2026, por `--dry-run`: **`CreateImage`,
`CreateSnapshot` e `RegisterImage` sao PERMITIDOS** -- os tres devolveram
`DryRunOperation`, "Request would have succeeded". E o corpo do documento do
Learner Lab lista "My AMIs" entre as AMIs suportadas para subir instancia. Ou
seja, a rota existe.

O que ela resolve depende do TAMANHO do volume, e e aqui que a intuicao erra.

### O root: assa bem

Pelos tempos do proprio `ubuntu-vm/ajustar.sh` (359 s no total), o que uma AMI
levaria pronto:

| etapa | tempo | assa? |
| :--- | ---: | :--- |
| preparacao | 24 s | nao |
| hostname | 6 s | **nao** -- a AMI nasce com um nome so |
| desligamento | 4 s | nao |
| utils | 76 s | sim |
| terraform | 62 s | nao -- e AWS, nao ansible |
| docker | 48 s | sim |
| k8s | 26 s | sim |
| dev_java | 58 s | sim |
| dev_node | 22 s | sim |
| code_server_ubuntu | 33 s | sim |
| **total** | **359 s** | **263 s assaveis (73%)** |

Um volume raiz tem 4 a 8 GB usados, e restaurar isso de snapshot custa menos de
um minuto -- e nem e lido por inteiro. O ganho e liquido.

### O volume de modelos: NAO assa, e a conta prova

A tentacao e obvia: snapshot do `/models` com os GGUF dentro, e o download
desaparece. Mas o download medido na Fase H foi de **59,03 GiB em 7 min 53 s =
134 MB/s**, e o teto de um gp3 no default e ~125 MB/s. **O download estava
preso no disco, nao na rede.** Entao:

| | relogio |
| :--- | ---: |
| baixar os 77 GiB do conjunto novo | **10 min 17 s** |
| restaurar os mesmos 77 GiB de snapshot (lazy load, mesmo teto) | **11 min 1 s** |

Volume restaurado de snapshot tem **lazy loading**: o bloco so vem do S3 na
primeira leitura, no mesmo teto de throughput. Para 4 GB isso e invisivel; para
77 GiB e um empate -- e pode ser pior, porque a latencia por bloco vindo do S3
e maior que a de um gp3 local.

**Entao o snapshot de modelos nao se justifica pelo relogio.** Ele se justifica
por outras tres coisas, que valem dizer para a decisao nao ficar baseada numa
economia de tempo que nao existe:

- independencia do HuggingFace (disponibilidade, limite de taxa, URL que muda);
- sobrevive ao `destruir.sh`, que hoje apaga 77 GiB sem rede de seguranca --
  e o aviso do proprio `destruir.sh` manda conferir o S3, que nunca existiu;
- conteudo deterministico: ninguem re-quantiza o arquivo debaixo da medicao.

Custo: ~USD 3,85/mes de snapshot, no orcamento do lab.

### O que NENHUMA AMI remove

- **hostname por no.** A imagem nasce com um nome; sete nos sairiam iguais.
  O `ansible_hostname.yml` continua necessario.
- **`/etc/hosts`.** Os IPs privados mudam quando as instancias sao recriadas.
- **`kubeadm init` e `join`.** O token e temporario e os SANs do certificado
  sao do IP do momento -- este projeto ja pagou essa licao com o endpoint no IP
  publico.

### E tres coisas obrigatorias ANTES de tirar a imagem

Senao a AMI nasce quebrada:

```bash
sudo kubeadm reset -f                  # senao a imagem carrega etcd de outro cluster
sudo cloud-init clean --logs           # para o cloud-init reexecutar na instancia nova
sudo rm -f /etc/ssh/ssh_host_*         # senao os sete nos compartilham identidade
sudo truncate -s 0 /etc/machine-id     # idem, para journald e systemd
```

### A ordem, e por que ela importa

Assar antes de medir perde a medicao de base para sempre, e sem base nao da
para dizer que a AMI ajudou. Entao:

1. subir o cluster uma vez, **cronometrado** (`cronometro.sh`);
2. baixar os modelos, medindo;
3. no fim da sessao, limpar e assar: AMI de um no pronto e, se a robustez
   justificar, snapshot do `/models`;
4. destruir;
5. subir de novo com a AMI e medir **a mesma coisa** -- a diferenca das duas
   linhas do CSV e o ganho real.

**Previsao registrada antes de medir:** a AMI corta de 60 a 75% do tempo de
ansible e **nada** do terraform nem do `kubeadm`; o snapshot de modelos fica
entre empate e 10% pior no relogio da primeira subida. Se o snapshot vier
melhor que o download, a premissa do lazy loading esta errada e vale investigar
antes de publicar.

Com a base medida (504 s, dos quais 302 s de ansible), a previsao fica em
numero: a AMI levaria a subida do zero para algo entre **4 min 20 s e 5 min**,
economizando de 3 a 4 minutos. Vale, mas e menos espetacular do que parecia
antes de medir -- e **nao resolve** os 2 min do `kubeadm`, que agora sao a
maior parte do que sobra.

Falta um numero para fechar essa conta: **quanto de cada playbook**. O
cronometro mede o ansible como um bloco so, e so o `hostname` e o `hosts` nao
assam. Acrescentar a mesma cronometragem por playbook no `genai/ajustar.sh` --
como o `ubuntu-vm/ajustar.sh` ja tem -- diria exatamente quanto a AMI compra,
em vez de estimar por analogia.

## Ainda em aberto

- **O nó de GPU (`g6f.large`, 1/8 de L4) cabe nesta subnet**, porque a AZ está
  fixada em `us-east-1a` — uma das quatro que ofertam todos os tipos do plano,
  a GPU inclusive (`1f`, que o shift pegou por sorte, não oferta). A
  recomendação segue a mesma: rodá-lo **fora do k8s**, via SSH com a DLAMI
  `ami-08cd9f6cf45ce3c86`, porque é baseline de nó único e assim evita device
  plugin. Mas hoje **não há instância livre**: 7 nós + code-server = 8 de 9, e
  a 9ª é a margem de manobra.
- Se o MTU de 8916 não melhorar os 285 Mbit/s medidos, o teto é da instância e
  o caminho é `c5n.large` (até 25 Gbps).
- **O NodePort 30678 (n8n) está acessível da internet com `admin/admin`.** É
  consciente, não esquecimento: o lab é efêmero e a turma precisa alcançar a
  UI. Fica registrado para que a decisão seja decisão.
- O executor da fila morre no stop/start da instância e precisa ser relançado à
  mão:
  `setsid nohup sh ~/fila/executar.sh > ~/fila/executor.log 2>&1 < /dev/null &`
