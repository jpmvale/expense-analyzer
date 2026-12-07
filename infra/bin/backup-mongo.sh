#!/usr/bin/env bash
# Backup diário do Mongo do expense-analyzer.
#
# Roda pelo cron do usuário deploy. Mantém RETENCAO_DIAS arquivos e apaga os
# mais velhos — sem isso o disco enche em silêncio e o backup vira o problema.
#
# `set -o pipefail` importa aqui: o dump é canalizado pro tar, e sem ele um
# mongodump que falhasse ainda produziria um .tar.gz de aparência normal, só
# que vazio. Backup silenciosamente vazio é pior que backup nenhum.
set -euo pipefail

DESTINO="${HOME}/backups/expense-analyzer"
RETENCAO_DIAS=14
CONTAINER="expense-analyzer-mongo-1"
BANCO="credit-card"
CARIMBO="$(date +%Y-%m-%d_%H%M%S)"
ARQUIVO="${DESTINO}/${BANCO}_${CARIMBO}.tar.gz"

mkdir -p "$DESTINO"

if ! docker ps --format '{{.Names}}' | grep -qx "$CONTAINER"; then
  echo "[$(date -Is)] ERRO: container ${CONTAINER} não está rodando" >&2
  exit 1
fi

docker exec "$CONTAINER" sh -c "rm -rf /tmp/bkp && mongodump --db=${BANCO} --out=/tmp/bkp --quiet && cd /tmp/bkp && tar czf - ${BANCO}" > "$ARQUIVO"
docker exec "$CONTAINER" rm -rf /tmp/bkp

# Um dump válido do credit-card não tem como ser menor que uns poucos KB. Se
# veio menor, algo falhou no meio do pipe e é melhor barrar agora do que
# descobrir na hora de restaurar.
TAMANHO=$(stat -c%s "$ARQUIVO")
if [ "$TAMANHO" -lt 2048 ]; then
  echo "[$(date -Is)] ERRO: backup suspeito (${TAMANHO} bytes) — removendo" >&2
  rm -f "$ARQUIVO"
  exit 1
fi

# Confere que o tar abre e traz os .bson esperados.
#
# A listagem é capturada antes de ser filtrada porque o pipe apagava a diferença
# entre "o backup está ruim" e "não deu para conferir o backup" — mesma mensagem
# para duas coisas que pedem reações opostas. Ver `backup-coda.sh`, onde isso
# custou um diagnóstico em 08/08/2026.
set +e
LISTAGEM=$(tar tzf "$ARQUIVO" 2>&1)
CODIGO_LISTA=$?
set -e

# Recusado não é apagado: o arquivo é a evidência de qual dos dois casos foi.
quarentena() {
  mv -f "$ARQUIVO" "${ARQUIVO}.rejeitado"
  echo "  backup preservado em ${ARQUIVO}.rejeitado" >&2
}

if [ "$CODIGO_LISTA" -ne 0 ]; then
  echo "[$(date -Is)] ERRO: a VERIFICAÇÃO falhou — tar tzf saiu com ${CODIGO_LISTA}." >&2
  echo "  Isto não diz que o backup está ruim, diz que não foi possível conferir." >&2
  echo "${LISTAGEM}" | tail -5 | sed 's/^/    /' >&2
  quarentena
  exit 1
fi

if ! grep -q "${BANCO}/purchases.bson" <<< "$LISTAGEM"; then
  echo "[$(date -Is)] ERRO: backup sem ${BANCO}/purchases.bson." >&2
  echo "  $(grep -c '\.bson$' <<< "$LISTAGEM") arquivo(s) .bson no tar:" >&2
  grep '\.bson$' <<< "$LISTAGEM" | sed 's/^/    /' >&2
  quarentena
  exit 1
fi

find "$DESTINO" -name "${BANCO}_*.tar.gz.rejeitado" -type f -mtime +7 -delete

find "$DESTINO" -name "${BANCO}_*.tar.gz" -type f -mtime "+${RETENCAO_DIAS}" -delete

# Cópia externa. O backup local protege contra erro de aplicação; não protege
# contra perder a máquina, que é onde ele mora. Roda DEPOIS da validação e da
# retenção: se o envio falhar, o dump do dia já está seguro em disco e o erro
# sai alto, em vez de virar um backup que ninguém sabe que não existe.
if ! "${HOME}/bin/cifrar-enviar-r2.sh" "$ARQUIVO" "expense-analyzer/$(basename "$ARQUIVO")" "$RETENCAO_DIAS"; then
  echo "[$(date -Is)] ERRO: backup local ok, mas o envio cifrado ao R2 falhou (nada saiu em claro)" >&2
  exit 1
fi

echo "[$(date -Is)] ok: ${ARQUIVO} ($(numfmt --to=iec "$TAMANHO")) — $(ls -1 "${DESTINO}" | wc -l) backups retidos"
