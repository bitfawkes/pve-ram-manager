#!/bin/bash
# install.sh — installazione RAM Manager in Proxmox VE 9.3.1
#
# Uso:
#   ./install.sh            installa (con backup automatico)
#   ./install.sh --dry-run  mostra cosa farebbe senza toccare nulla
#   ./install.sh --rollback ripristina il backup più recente
#
# Lo script NON riavvia i servizi e NON modifica configurazioni PVE:
# l'attivazione del servizio resta un passo esplicito dell'operatore.

set -euo pipefail

SRC="$(cd "$(dirname "$0")" && pwd)/src"
STAMP="$(date +%Y%m%d-%H%M%S)"
BK="/root/pve-ram-manager-backup-$STAMP"
DRY=0
MODE="install"

for a in "$@"; do
    case "$a" in
        --dry-run)  DRY=1 ;;
        --rollback) MODE="rollback" ;;
        *) echo "opzione sconosciuta: $a" >&2; exit 2 ;;
    esac
done

# ---------------------------------------------------------------- rollback
if [ "$MODE" = "rollback" ]; then
    LAST="$(ls -1d /root/pve-ram-manager-backup-* 2>/dev/null | sort | tail -1)"
    [ -n "$LAST" ] || { echo "nessun backup trovato" >&2; exit 1; }
    echo "ripristino da $LAST"
    ( cd "$LAST" && tar xzf files.tar.gz -C / )
    echo "ripristinato. Riavviare il servizio a mano: systemctl restart pve-rammanager"
    exit 0
fi

# ------------------------------------------------------------ file da copiare
declare -A FILES=(
    ["$SRC/PVE/RAMManager.pm"]="/usr/share/perl5/PVE/RAMManager.pm"
    ["$SRC/PVE/Service/RAMManager.pm"]="/usr/share/perl5/PVE/Service/RAMManager.pm"
    ["$SRC/PVE/API2/RAMManager.pm"]="/usr/share/perl5/PVE/API2/RAMManager.pm"
)
for f in rammanager rammanager-overview rammanager-orchestration \
         rammanager-panels rammanager-container-detail rammanager-menu; do
    FILES["$SRC/ui/$f.js"]="/usr/share/pve-manager/js/pve-$f.js"
done

# --------------------------------------------------------------- verifiche
echo "== verifica prerequisiti"
[ -f /etc/pve/.version ] || { echo "non sembra un nodo Proxmox VE" >&2; exit 1; }
PVEVER="$(pveversion | awk -F/ '{print $2}' | cut -d/ -f1)"
echo "   Proxmox VE: $PVEVER"
case "$PVEVER" in
    9.*) : ;;
    *)   echo "   ATTENZIONE: testato su PVE 9.3.1, trovato $PVEVER" ;;
esac

echo "== verifica sintassi Perl"
for p in src/PVE/RAMManager.pm src/PVE/Service/RAMManager.pm \
         src/PVE/API2/RAMManager.pm; do
    perl -I"$SRC" -c "$(dirname "$0")/$p" 2>&1 | grep -q "syntax OK" \
        || { echo "ERRORE di sintassi in $p" >&2; exit 1; }
done
echo "   OK"

echo "== verifica sintassi JavaScript"
if command -v node >/dev/null 2>&1; then
    for j in "$SRC"/ui/*.js; do
        node --check "$j" || { echo "ERRORE JS: $j" >&2; exit 1; }
    done
    echo "   OK"
else
    echo "   node non disponibile: salto (verificare a mano)"
fi

# ------------------------------------------------------------------ backup
echo "== backup in $BK"
if [ "$DRY" = "0" ]; then
    mkdir -p "$BK"
    TOLIST=""
    for dst in "${FILES[@]}"; do
        [ -e "$dst" ] && TOLIST="$TOLIST $dst"
    done
    if [ -n "$TOLIST" ]; then
        tar czf "$BK/files.tar.gz" $TOLIST
    fi
    md5sum "${FILES[@]}" > "$BK/md5.nuovi" 2>/dev/null || true
    echo "   salvato: $(du -h "$BK/files.tar.gz" 2>/dev/null | cut -f1)"
else
    echo "   (dry-run: nessun backup creato)"
fi

# -------------------------------------------------------------- installazione
echo "== installazione"
for src_f in "${!FILES[@]}"; do
    dst="${FILES[$src_f]}"
    if [ "$DRY" = "1" ]; then
        echo "   [dry-run] $src_f -> $dst"
        continue
    fi
    install -m 0644 "$src_f" "$dst"
    echo "   $dst"
done

# ------------------------------------------------------- directory di stato
if [ "$DRY" = "0" ]; then
    install -d -m 0700 /var/lib/pve-rammanager
    echo "   /var/lib/pve-rammanager (0700)"
fi

# --------------------------------------------------- cache-busting WebGUI
# index.html.tpl include i nostri .js con ?ver=<timestamp> FISSO. Senza
# aggiornarlo, dopo un deploy il browser continua a servire il JavaScript
# dalla cache e le modifiche alla UI non compaiono (sintomo tipico: la
# colonna nuova non appare, la griglia resta vuota). Si aggiorna il ver di
# tutti i nostri script a ogni installazione.
TPL=/usr/share/pve-manager/index.html.tpl
if [ "$DRY" = "0" ] && [ -f "$TPL" ]; then
    NEWVER=$(date +%s)
    cp -a "$TPL" "$TPL.bak.$NEWVER"
    for js in rammanager rammanager-overview rammanager-orchestration \
              rammanager-panels rammanager-container-detail rammanager-menu; do
        sed -i "s|pve-$js\.js?ver=[0-9]*|pve-$js.js?ver=$NEWVER|g" "$TPL"
    done
    echo "   $TPL (ver=$NEWVER)"
fi

echo
echo "== installazione completata"
echo "   Backup:  $BK"
echo "   Rollback: $0 --rollback"
echo
echo "   Passi successivi (NON eseguiti automaticamente):"
echo "     systemctl restart pveproxy        # ricarica il Perl e il tpl"
echo "     systemctl restart pve-rammanager"
echo "     journalctl -u pve-rammanager -n 30"
echo "     systemctl status pve-rammanager"
