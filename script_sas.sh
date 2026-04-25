#!/bin/bash

# Diagnóstico autônomo de discos SAS — HP Smart Array P420
# Estratégia: testes rápidos primeiro; aprofunda somente em discos com anomalias.

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
BOLD='\033[1m'
NC='\033[0m'

LOGFILE="/var/log/disk_diagnostics_$(date +%Y%m%d_%H%M%S).log"
ISSUES_TOTAL=0
declare -a DISKS_WITH_ISSUES=()
CTRL_SLOT=""
SMART_BASE_DEV=""
declare -a PD_IDS=()

EMAIL_RECIPIENT="julianoas@gmail.com"
EMAIL_FROM="disktest@$(hostname -f 2>/dev/null || hostname -s)"
GMAIL_MX="gmail-smtp-in.l.google.com"

# Thresholds para suspeita de problema
THRESH_TEMP=55          # °C
THRESH_DEFECTS=0        # grown defects
THRESH_UNCORRECTED=0    # erros de leitura/escrita não corrigidos

# ─── helpers de log ──────────────────────────────────────────────────────────
log()      { echo -e "$1" | tee -a "$LOGFILE"; }
log_section() { log "\n${BLUE}${BOLD}▶ $1${NC}"; }
log_ok()   { log "  ${GREEN}✓ $1${NC}"; }
log_warn() { log "  ${YELLOW}⚠ $1${NC}"; }
log_err()  { log "  ${RED}✗ $1${NC}"; }

# ─── dependências ────────────────────────────────────────────────────────────
install_deps() {
    log_section "Verificando e instalando dependências..."
    apt-get update -qq 2>>"$LOGFILE" || true
    apt-get install -y -qq smartmontools 2>>"$LOGFILE" \
        || log_warn "Falha ao instalar smartmontools"

    if ! command -v ssacli &>/dev/null; then
        apt-get install -y -qq ssacli 2>>"$LOGFILE" \
            || log_warn "ssacli não disponível — diagnóstico HP será limitado"
    fi

    # dig para resolução MX dinâmica (opcional — fallback embutido no script)
    if ! command -v dig &>/dev/null; then
        apt-get install -y -qq dnsutils bind-tools 2>>"$LOGFILE" || true
    fi

    log_ok "Dependências OK"
}

# ─── detectar controladora ───────────────────────────────────────────────────
find_controller() {
    log_section "Detectando controladora HP Smart Array..."

    local output
    output=$(ssacli ctrl all show 2>/dev/null) || {
        log_err "ssacli não encontrou controladoras. Abortando."
        exit 1
    }

    CTRL_SLOT=$(echo "$output" | grep -oP 'Slot \K[0-9]+' | head -1)
    local model
    model=$(echo "$output" | grep -oP 'HP [^\(]+' | head -1 | xargs)

    if [ -z "$CTRL_SLOT" ]; then
        log_err "Não foi possível determinar o slot da controladora."
        exit 1
    fi

    log_ok "Controladora: ${model:-Desconhecida} — Slot $CTRL_SLOT"
}

# ─── enumerar discos físicos ─────────────────────────────────────────────────
enumerate_disks() {
    log_section "Enumerando discos físicos na controladora (Slot $CTRL_SLOT)..."

    local raw
    raw=$(ssacli ctrl slot="$CTRL_SLOT" pd all show 2>/dev/null)

    mapfile -t PD_IDS < <(echo "$raw" | grep -oP '\d+[IO]:\d+:\d+')

    if [ ${#PD_IDS[@]} -eq 0 ]; then
        log_err "Nenhum disco físico encontrado na controladora."
        exit 1
    fi

    log_ok "Total de discos físicos: ${#PD_IDS[@]}"
    log "  IDs: ${PD_IDS[*]}"

    # Mostra status rápido de cada disco já nesta etapa
    local idx=0
    for pd_id in "${PD_IDS[@]}"; do
        local st
        st=$(ssacli ctrl slot="$CTRL_SLOT" pd "$pd_id" show 2>/dev/null \
             | grep -oP '(?<=Status: )\S+' || echo "N/A")
        log "    Disco $pd_id — Status inicial: $st  (índice cciss,$idx)"
        idx=$((idx+1))
    done
}

# ─── encontrar dispositivo base para smartctl ────────────────────────────────
find_smartctl_base_device() {
    log_section "Identificando dispositivo para acesso SMART..."

    # smartctl --scan-open detecta drives HP RAID automaticamente
    local scanned
    scanned=$(smartctl --scan-open 2>/dev/null \
              | grep -iE 'cciss|hpsa|megaraid' | awk '{print $1}' | head -1)

    if [ -n "$scanned" ] && [ -b "$scanned" ]; then
        SMART_BASE_DEV="$scanned"
    elif [ -b /dev/sda ]; then
        SMART_BASE_DEV="/dev/sda"
    else
        SMART_BASE_DEV=$(ls /dev/sg? 2>/dev/null | head -1)
    fi

    if [ -z "$SMART_BASE_DEV" ]; then
        log_err "Não foi possível encontrar dispositivo de bloco para SMART."
        exit 1
    fi

    log_ok "Dispositivo base SMART: $SMART_BASE_DEV"
}

# ─── FASE 1: teste rápido por disco ──────────────────────────────────────────
# Retorna via variável QUICK_ISSUES (int) para evitar conflito com set -e
quick_test() {
    local pd_id="$1"
    local idx="$2"
    QUICK_ISSUES=0
    local -a issue_list=()

    log "\n${GREEN}┌─ Teste Rápido › Disco $pd_id (cciss,$idx) ─────────────${NC}"

    # 1. ssacli: status, temperatura, modelo
    local detail
    detail=$(ssacli ctrl slot="$CTRL_SLOT" pd "$pd_id" show detail 2>/dev/null)

    local status temp max_temp model rpm
    status=$(echo "$detail"  | grep -oP '(?<=Status: )\S+' | head -1 || echo "N/A")
    temp=$(echo "$detail"    | grep -oP '(?<=Current Temperature \(C\): )\d+' | head -1 || echo "0")
    max_temp=$(echo "$detail"| grep -oP '(?<=Maximum Temperature \(C\): )\d+' | head -1 || echo "0")
    model=$(echo "$detail"   | grep -oP '(?<=Model: ).+' | head -1 | xargs || echo "N/A")
    rpm=$(echo "$detail"     | grep -oP '(?<=Rotational Speed: )\d+' | head -1 || echo "N/A")

    log "  Modelo : $model | RPM: $rpm"
    log "  Status ssacli : $status | Temp: ${temp}°C (máx histórico: ${max_temp}°C)"

    if [ "$status" != "OK" ]; then
        QUICK_ISSUES=$((QUICK_ISSUES+1))
        issue_list+=("Status ssacli anormal: $status")
        log_err "Status ssacli: $status"
    else
        log_ok "Status ssacli: OK"
    fi

    if [ "${temp:-0}" -gt "$THRESH_TEMP" ]; then
        QUICK_ISSUES=$((QUICK_ISSUES+1))
        issue_list+=("Temperatura: ${temp}°C (limite: ${THRESH_TEMP}°C)")
        log_err "Temperatura acima do limite: ${temp}°C"
    fi

    # 2. SMART health geral
    local smart_h
    smart_h=$(smartctl -d "cciss,$idx" -H "$SMART_BASE_DEV" 2>/dev/null)

    if echo "$smart_h" | grep -qi "FAILED"; then
        QUICK_ISSUES=$((QUICK_ISSUES+1))
        issue_list+=("SMART Health: FAILED")
        log_err "SMART Health: FAILED"
    elif echo "$smart_h" | grep -qi "PASSED"; then
        log_ok "SMART Health: PASSED"
    else
        log_warn "SMART Health: resultado não encontrado (driver pode não suportar)"
    fi

    # 3. Contadores de erro SAS (leitura e escrita não corrigidos)
    local err_log
    err_log=$(smartctl -d "cciss,$idx" -l error "$SMART_BASE_DEV" 2>/dev/null)

    # Formato: read:  <fast> <delayed> <rewrites> <total_corr> <invocations> <uncorrected>
    local unc_read unc_write
    unc_read=$(echo  "$err_log" | awk '/^read:/{print  $NF}' | head -1 || echo "0")
    unc_write=$(echo "$err_log" | awk '/^write:/{print $NF}' | head -1 || echo "0")
    unc_read=${unc_read:-0}; unc_write=${unc_write:-0}

    log "  Erros não corrigidos — Leitura: $unc_read | Escrita: $unc_write"

    if [ "$unc_read" -gt "$THRESH_UNCORRECTED" ] || \
       [ "$unc_write" -gt "$THRESH_UNCORRECTED" ]; then
        QUICK_ISSUES=$((QUICK_ISSUES+1))
        issue_list+=("Erros não corrigidos: leit=$unc_read escr=$unc_write")
        log_err "Erros não corrigidos detectados!"
    else
        log_ok "Sem erros não corrigidos"
    fi

    # 4. Grown defect list (setores defeituosos acumulados)
    local defects
    defects=$(smartctl -d "cciss,$idx" -l defects "$SMART_BASE_DEV" 2>/dev/null \
              | grep -oP '(?<=Elements in grown defect list: )\d+' || echo "0")
    defects=${defects:-0}

    log "  Grown defects: $defects"
    if [ "$defects" -gt "$THRESH_DEFECTS" ]; then
        QUICK_ISSUES=$((QUICK_ISSUES+1))
        issue_list+=("Grown defects: $defects (esperado: 0)")
        log_err "Grown defects: $defects"
    else
        log_ok "Grown defects: 0"
    fi

    # 5. Resultado do último self-test SMART (se houver histórico)
    local last_test
    last_test=$(smartctl -d "cciss,$idx" -l selftest "$SMART_BASE_DEV" 2>/dev/null \
                | awk '/# +1 /{print; exit}')

    if [ -n "$last_test" ]; then
        log "  Último self-test: $last_test"
        if echo "$last_test" | grep -qi "failed\|error"; then
            QUICK_ISSUES=$((QUICK_ISSUES+1))
            issue_list+=("Último SMART self-test falhou")
            log_err "Último SMART self-test falhou!"
        fi
    fi

    log "${GREEN}└──────────────────────────────────────────────────────${NC}"

    if [ ${#issue_list[@]} -gt 0 ]; then
        log_warn "Disco $pd_id: ${#issue_list[@]} anomalia(s) — teste profundo agendado"
        for issue in "${issue_list[@]}"; do
            log "    → $issue"
        done
    else
        log_ok "Disco $pd_id: Saudável — nenhuma anomalia detectada"
    fi
}

# ─── FASE 2: teste profundo (só executado se houver suspeita) ─────────────────
deep_test() {
    local pd_id="$1"
    local idx="$2"

    log "\n${RED}${BOLD}╔══════════════════════════════════════════════════════╗"
    log "║  TESTE PROFUNDO › Disco $pd_id  (cciss,$idx)           ║"
    log "╚══════════════════════════════════════════════════════╝${NC}"

    # 1. Dump completo SMART
    log_section "1/5 — Dados SMART completos:"
    smartctl -d "cciss,$idx" -a "$SMART_BASE_DEV" 2>&1 | tee -a "$LOGFILE"

    # 2. Background scan (verredura interna do firmware)
    log_section "2/5 — Resultado da varredura em background:"
    smartctl -d "cciss,$idx" -l background "$SMART_BASE_DEV" 2>&1 | tee -a "$LOGFILE"

    # 3. Log de erros detalhado
    log_section "3/5 — Log de erros detalhado (últimas 50 entradas):"
    smartctl -d "cciss,$idx" -l xerror,50 "$SMART_BASE_DEV" 2>&1 | tee -a "$LOGFILE"

    # 4. SMART short self-test (não-destrutivo, ~2 min)
    log_section "4/5 — SMART Short Self-Test (aguarda conclusão)..."
    smartctl -d "cciss,$idx" -t short "$SMART_BASE_DEV" 2>&1 | tee -a "$LOGFILE"

    log "  Aguardando conclusão do short self-test (máx 3 minutos)..."
    local waited=0
    while [ $waited -lt 180 ]; do
        sleep 15
        waited=$((waited+15))
        local progress
        progress=$(smartctl -d "cciss,$idx" -l selftest "$SMART_BASE_DEV" 2>/dev/null | head -6)
        if ! echo "$progress" | grep -qi "in progress\|% of test remaining"; then
            log "  Concluído após ${waited}s."
            break
        fi
        log "  Ainda em execução... ${waited}s"
    done

    local selftest_result
    selftest_result=$(smartctl -d "cciss,$idx" -l selftest "$SMART_BASE_DEV" 2>&1)
    echo "$selftest_result" | tee -a "$LOGFILE"

    # 5. Teste de leitura estendido (1 GB, não-destrutivo, no dispositivo lógico)
    log_section "5/5 — Teste de leitura estendido (1 GB):"
    local logical_dev
    logical_dev=$(lsblk -dn -o NAME 2>/dev/null | grep "^sd" | head -1)
    logical_dev="${logical_dev:+/dev/$logical_dev}"
    logical_dev="${logical_dev:-/dev/sda}"

    log "  Dispositivo lógico: $logical_dev"
    dd if="$logical_dev" of=/dev/null bs=1M count=1024 status=progress 2>&1 \
        | tee -a "$LOGFILE"

    # Diagnóstico ssacli detalhado
    log_section "ssacli — detalhe completo do disco $pd_id:"
    ssacli ctrl slot="$CTRL_SLOT" pd "$pd_id" show detail 2>&1 | tee -a "$LOGFILE"

    # Veredicto final do teste profundo
    log "\n${BOLD}--- Veredicto Teste Profundo › Disco $pd_id ---${NC}"
    if echo "$selftest_result" | grep -qi "Completed without error"; then
        log_warn "Short self-test OK. Anomalias iniciais merecem monitoramento contínuo."
        DISKS_WITH_ISSUES+=("$pd_id:SUSPEITO")
    elif echo "$selftest_result" | grep -qi "failed\|error"; then
        log_err "Short self-test FALHOU! Disco $pd_id com FALHA CRÍTICA."
        log "${RED}  Substituição recomendada imediatamente.${NC}"
        log "  Para long test (horas, mais detalhado):"
        log "    smartctl -d cciss,$idx -t long $SMART_BASE_DEV"
        DISKS_WITH_ISSUES+=("$pd_id:FALHA_CRITICA")
    else
        log_warn "Resultado do self-test inconclusivo para $pd_id. Verifique o log."
        DISKS_WITH_ISSUES+=("$pd_id:INCONCLUSIVO")
    fi
}

# ─── envio de e-mail ─────────────────────────────────────────────────────────
# Envia diretamente ao MX do Gmail via SMTP sem autenticação (SMTP direto,
# como qualquer servidor de e-mail faz). Requer porta 25 liberada no firewall.
send_report() {
    local status_label="$1"   # OK | AVISO | CRITICO
    local summary="$2"
    local logfile="$3"

    local subject boundary filename encoded_log tmp_mail mx_host
    subject="[disktest][$status_label] $(hostname -s) — $(date '+%Y-%m-%d %H:%M')"
    boundary="disktest_$(date +%s)"
    filename=$(basename "$logfile")
    encoded_log=$(base64 "$logfile")
    tmp_mail=$(mktemp /tmp/disktest_mail_XXXXXX)

    # Resolve MX dinamicamente; cai no MX conhecido se dig não estiver disponível
    mx_host=$(dig +short MX gmail.com 2>/dev/null \
              | sort -n | awk 'NR==1{print $2}' | sed 's/\.$//')
    mx_host="${mx_host:-$GMAIL_MX}"

    {
        printf "To: %s\r\n"          "$EMAIL_RECIPIENT"
        printf "From: %s\r\n"        "$EMAIL_FROM"
        printf "Subject: %s\r\n"     "$subject"
        printf "MIME-Version: 1.0\r\n"
        printf "Content-Type: multipart/mixed; boundary=\"%s\"\r\n" "$boundary"
        printf "\r\n"
        printf -- "--%s\r\n"         "$boundary"
        printf "Content-Type: text/plain; charset=utf-8\r\n\r\n"
        printf "%s\r\n\r\n"          "$summary"
        printf -- "--%s\r\n"         "$boundary"
        printf "Content-Type: application/octet-stream\r\n"
        printf "Content-Disposition: attachment; filename=\"%s\"\r\n" "$filename"
        printf "Content-Transfer-Encoding: base64\r\n\r\n"
        printf "%s\r\n"              "$encoded_log"
        printf -- "--%s--\r\n"       "$boundary"
    } > "$tmp_mail"

    curl --silent --show-error \
         --url "smtp://$mx_host:25" \
         --mail-from "$EMAIL_FROM" \
         --mail-rcpt "$EMAIL_RECIPIENT" \
         --upload-file "$tmp_mail" \
         2>>"$LOGFILE" \
        && log_ok "Relatório enviado para $EMAIL_RECIPIENT (via $mx_host)" \
        || log_err "Falha ao enviar e-mail — porta 25 bloqueada ou MX inacessível"

    rm -f "$tmp_mail"
}

# ─── main ─────────────────────────────────────────────────────────────────────
main() {
    mkdir -p "$(dirname "$LOGFILE")"

    log "${GREEN}${BOLD}"
    log "╔══════════════════════════════════════════════════════╗"
    log "║   Diagnóstico Autônomo SAS — HP Smart Array P420     ║"
    log "╚══════════════════════════════════════════════════════╝${NC}"
    log "Início : $(date)"
    log "Log    : $LOGFILE\n"

    install_deps
    find_controller
    enumerate_disks
    find_smartctl_base_device

    # ── Fase 1: testes rápidos ──────────────────────────────────────────────
    log "\n${BOLD}══════════ FASE 1 — Testes Rápidos (${#PD_IDS[@]} disco(s)) ══════════${NC}"

    local -a needs_deep=()
    local idx=0

    for pd_id in "${PD_IDS[@]}"; do
        quick_test "$pd_id" "$idx"
        if [ "$QUICK_ISSUES" -gt 0 ]; then
            ISSUES_TOTAL=$((ISSUES_TOTAL+1))
            needs_deep+=("$pd_id:$idx")
        fi
        idx=$((idx+1))
    done

    log "\n${BOLD}Resumo Fase 1:${NC}"
    log "  Discos testados      : ${#PD_IDS[@]}"
    log "  Discos com anomalias : ${#needs_deep[@]}"

    # ── Fase 2: testes profundos ────────────────────────────────────────────
    if [ ${#needs_deep[@]} -gt 0 ]; then
        log "\n${BOLD}══════════ FASE 2 — Testes Profundos (${#needs_deep[@]} disco(s)) ══════════${NC}"

        for entry in "${needs_deep[@]}"; do
            IFS=':' read -r pd_id cciss_idx <<< "$entry"
            deep_test "$pd_id" "$cciss_idx"
        done
    else
        log "\n${GREEN}${BOLD}✓ Fase 2 não necessária — todos os discos estão saudáveis.${NC}"
    fi

    # ── Relatório final ─────────────────────────────────────────────────────
    log "\n${BOLD}══════════════════════════════════════════════════════${NC}"
    log "${BOLD}RELATÓRIO FINAL${NC}"
    log "══════════════════════════════════════════════════════"
    log "Término : $(date)"
    log "Log     : $LOGFILE"

    local status_label summary
    if [ ${#DISKS_WITH_ISSUES[@]} -gt 0 ]; then
        log "${RED}${BOLD}STATUS  : ATENÇÃO — discos com problemas:${NC}"
        summary="RESULTADO: CRÍTICO — ${#DISKS_WITH_ISSUES[@]} disco(s) com problemas.\n\n"
        for entry in "${DISKS_WITH_ISSUES[@]}"; do
            IFS=':' read -r d verdict <<< "$entry"
            log "  ${RED}► Disco $d — $verdict${NC}"
            summary+="  ► Disco $d — $verdict\n"
        done
        summary+="\nLog completo em anexo."
        status_label="CRITICO"
    elif [ "$ISSUES_TOTAL" -gt 0 ]; then
        log "${YELLOW}${BOLD}STATUS  : $ISSUES_TOTAL disco(s) com anomalias menores — monitorar.${NC}"
        summary="RESULTADO: AVISO — $ISSUES_TOTAL disco(s) com anomalias menores detectadas.\n\nMonitorar. Log completo em anexo."
        status_label="AVISO"
    else
        log "${GREEN}${BOLD}STATUS  : OK — todos os discos estão saudáveis.${NC}"
        summary="RESULTADO: OK — todos os ${#PD_IDS[@]} disco(s) estão saudáveis.\n\nLog completo em anexo."
        status_label="OK"
    fi

    log "\nEnviando relatório por e-mail..."
    send_report "$status_label" "$(echo -e "$summary")" "$LOGFILE"

    [ "$status_label" = "CRITICO" ] && exit 1
    [ "$status_label" = "AVISO"   ] && exit 2
    exit 0
}

main "$@"
