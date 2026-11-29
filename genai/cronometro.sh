# Cronometro de fases da subida do cluster. Para ser carregado com ".", nao
# executado:
#
#   . ./cronometro.sh
#   cron_inicio infra          # abre uma etapa
#   terraform apply -auto-approve
#   cron_fase terraform_apply  # fecha a fase anterior e marca esta
#   cron_resumo                # tabela ao final
#
# POR QUE ISTO EXISTE
#
# "Quanto custa subir isto do zero" e uma pergunta do plano que nunca foi
# medida, porque o cluster foi crescendo em cima de si mesmo: a Fase H
# acrescentou o node6 em um cluster que ja estava no ar, e a criacao original
# ficou sem registro. Depois de um destroy a oportunidade existe uma vez so --
# se ninguem cronometrar, o numero se perde e so volta no proximo destroy.
#
# As duracoes vao para um CSV com os horarios ABSOLUTOS de inicio e fim de
# cada fase. O intervalo entre dois scripts (iniciar.sh e k8s_create_cluster.sh
# rodam minutos depois um do outro, com gente no meio) nao conta como duracao
# de fase nenhuma, mas fica visivel na coluna de horario -- dai registrar o
# absoluto, e nao so o delta.
#
# sh puro e portavel de proposito: roda no dash do code-server Ubuntu e no
# bash do Amazon Linux, e "date -Iseconds" / "date -r" NAO sao portaveis entre
# GNU e BSD, por isso o formato de data e explicito.

CRON_LOG=${CRON_LOG:-$HOME/cronometro-genai.csv}

cron_humano() {
  cron_s=$1
  if [ "$cron_s" -ge 3600 ]; then
    echo "$((cron_s / 3600)) h $(((cron_s % 3600) / 60)) min"
  elif [ "$cron_s" -ge 60 ]; then
    echo "$((cron_s / 60)) min $((cron_s % 60)) s"
  else
    echo "$cron_s s"
  fi
}

cron_inicio() {
  CRON_ETAPA=${1:-etapa}
  CRON_T0=$(date +%s)
  CRON_ANTERIOR=$CRON_T0
  CRON_ANTERIOR_ISO=$(date +%Y-%m-%dT%H:%M:%S%z)
  if [ ! -f "$CRON_LOG" ]; then
    echo "etapa,fase,inicio,fim,duracao_s,duracao,acumulado_s" > "$CRON_LOG"
  fi
  echo ""
  echo "   [cronometro] etapa '$CRON_ETAPA' aberta em $CRON_ANTERIOR_ISO"
  echo "   [cronometro] log: $CRON_LOG"
  echo ""
}

cron_fase() {
  # Sem cron_inicio antes, nao faz nada: um script instrumentado nunca deve
  # quebrar por causa da cronometragem.
  [ -n "${CRON_T0:-}" ] || return 0
  cron_nome=$1
  cron_agora=$(date +%s)
  cron_agora_iso=$(date +%Y-%m-%dT%H:%M:%S%z)
  cron_dur=$((cron_agora - CRON_ANTERIOR))
  cron_acum=$((cron_agora - CRON_T0))
  printf '%s,%s,%s,%s,%s,%s,%s\n' \
    "$CRON_ETAPA" "$cron_nome" "$CRON_ANTERIOR_ISO" "$cron_agora_iso" \
    "$cron_dur" "$(cron_humano "$cron_dur")" "$cron_acum" >> "$CRON_LOG"
  printf '   [cronometro] %-26s %-14s (acumulado %s)\n' \
    "$cron_nome" "$(cron_humano "$cron_dur")" "$(cron_humano "$cron_acum")"
  CRON_ANTERIOR=$cron_agora
  CRON_ANTERIOR_ISO=$cron_agora_iso
}

cron_resumo() {
  [ -f "$CRON_LOG" ] || return 0
  echo ""
  echo "   [cronometro] etapa '$CRON_ETAPA':"
  awk -F, -v e="$CRON_ETAPA" 'NR>1 && $1==e {printf "     %-26s %s\n", $2, $6}' "$CRON_LOG"
  echo ""
  echo "   total da etapa: $(cron_humano "$((CRON_ANTERIOR - CRON_T0))")"
  echo ""
}
