# Proxmox RAM Manager

Allocazione dinamica della RAM per container LXC su Proxmox VE, con protezione anti-OOM basata su metriche cgroup v2 e integrazione nativa nella WebGUI.

![Proxmox VE](https://img.shields.io/badge/Proxmox_VE-9.x-orange)
![Debian](https://img.shields.io/badge/Debian-13.x_(trixie)-red)
![License](https://img.shields.io/badge/License-MIT-blue)

## Cosa fa

Il controller legge il consumo reale di ogni container dal cgroup v2 e adegua il limite `memory.max` per mantenerlo vicino a una percentuale obiettivo (default 80%).

Non usa il consumo nominale dichiarato nella configurazione LXC: usa `memory.current` meno la page cache, cioè la memoria effettivamente non recuperabile. La page cache viene reclaimata dal kernel quando serve, quindi includerla porterebbe ad allocazioni sovrastimate.

### Protezioni

Il controller non riduce mai la memoria sotto una soglia di sicurezza calcolata come:

```
floor = fabbisogno + margine
```

dove il fabbisogno è il massimo tra uso netto corrente, memoria anonima (non recuperabile) e picco recente osservato, e il margine è il 20% del fabbisogno con pavimento assoluto di 64 MiB e tetto a 1/3 del limite corrente.

Se il floor supera il limite corrente, la riduzione viene rifiutata con stato `blocked_floor`: meglio non toccare nulla che esporre il container a un OOM.

### Rilevamento OOM

Ogni container ha una baseline persistente in `/var/lib/pve-rammanager/oom-baseline.json`. Il controller confronta i contatori `memory.events` con i valori della baseline:

| Stato | Significato |
|---|---|
| `storico` | OOM presenti ma già registrati: nessuna azione |
| `nuovo` | Incremento reale rilevato: riduzioni sospese |
| `non_verificabile` | Contatori assenti o non attendibili |
| `nessuna_baseline` | Prima osservazione del container |
| `rigenerato` | cgroup ricreato (identità diversa) |

I contatori `oom` (eventi) e `oom_kill` (terminazioni effettive) sono distinti: misurano cose diverse e non vengono derivati l'uno dall'altro.

La baseline è azzerabile dalla WebGUI (pulsante **Azzera OOM**), che rimuove il punto di riferimento senza toccare i contatori del kernel (cumulativi, non azzerabili).

## Installazione

Requisiti: Proxmox VE 9.x, Perl, ExtJS 7 (fornito da Proxmox).

```bash
git clone https://github.com/bitfawkes/Proxmox-RAM-Manager.git
cd Proxmox-RAM-Manager
./install.sh --dry-run    # verifica senza modificare nulla
sudo ./install.sh
sudo systemctl restart pveproxy      # ricarica il modulo Perl
sudo systemctl restart pve-rammanager
```

Lo script:
- verifica sintassi Perl e JavaScript
- salva un backup dei file coinvolti
- installa 9 file
- crea `/var/lib/pve-rammanager` con permessi 0700
- aggiorna il parametro `?ver=` dei propri script in `index.html.tpl` (cache-busting)

Rollback: `./install.sh --rollback`

## Configurazione

La configurazione vive in `/etc/pve/datacenter.cfg`, chiave `rammanager`, come JSON base64 (schema v2). Si modifica dalla WebGUI.

| Parametro | Default | Descrizione |
|---|---|---|
| `target_pct` | 80 | Percentuale di utilizzo obiettivo |
| `tolerance_pct` | 5 | Banda morta attorno al target |
| `min_memory` | 128 MiB | Limite minimo assoluto |
| `max_memory` | 65536 MiB | Limite massimo assoluto |
| `max_increase_pct` | 50 | Variazione massima per singolo aumento |
| `max_decrease_pct` | 50 | Variazione massima per singola riduzione |
| `host_reserve` | 4096 MiB | RAM host da non allocare |
| `stability_samples` | 5 | Campioni stabili prima di agire |
| `min_interval` | 300 s | Intervallo minimo tra variazioni |
| `metric` | `current` | `current` (meno cache) o `anon` |

## Architettura

```
src/
  PVE/RAMManager.pm           motore: lettura cgroup, decisione, persistenza
  PVE/Service/RAMManager.pm   loop del controller systemd
  PVE/API2/RAMManager.pm      endpoint REST
  ui/
    rammanager.js             utilità condivise, client API, pannello legacy
    rammanager-overview.js    pagina "RAM Manager"
    rammanager-orchestration.js  pagina "Orchestration"
    rammanager-panels.js      impostazioni e storico
    rammanager-menu.js        voce di menu
    rammanager-container-detail.js  dettaglio container
  bin/, sbin/                 wrapper eseguibili
t/rammanager.t                suite di test (50 test)
```

### Endpoint REST

Montati su `/api2/extjs/rammanager` (non sotto `/nodes/{node}`):

| Metodo | Path | Descrizione |
|---|---|---|
| GET | `/config` | Configurazione globale |
| PUT | `/config` | Aggiorna configurazione |
| GET | `/containers` | Elenco con statistiche e parametri |
| GET | `/containers/{vmid}` | Parametri effettivi |
| PUT | `/containers/{vmid}` | Override individuale |
| DELETE | `/containers/{vmid}` | Rimuove l'override |
| POST | `/apply` | Applica parametri a container selezionati |
| GET | `/plan` | Piano di orchestrazione (dry-run) |
| POST | `/plan/apply` | Applica il piano |
| POST | `/oom/reset` | Azzera la baseline OOM |
| GET | `/history` | Storico delle azioni |
| GET | `/rrddata` | Serie temporali per i grafici |

## Test

```bash
perl -I src t/rammanager.t          # 49 test
perl -I src t/rammanager.t --real   # 52 test, include letture cgroup reali
```

La suite copre: metrica netta vs grezza, taint mode di Perl, decadimento dei picchi, plausibilità dei picchi osservati, calcolo del floor, persistenza della baseline, reset OOM.

## Note tecniche

### Taint mode

Il servizio eredita il taint mode da `PVE::Daemon`. In questa modalità né `+ 0` né `sprintf` rimuovono il taint: solo l'estrazione delle cifre con un pattern di cattura (`m/^(\d+)$/`) produce un valore pulito. Tutti i valori letti dal cgroup passano da `_num()`, altrimenti finirebbero in `sysopen` e farebbero fallire l'hotplug con `Insecure dependency in sysopen`.

### Picchi osservati

I picchi hanno un TTL di 2 ore e un decadimento dell'1% per ciclo. Il picco cumulativo del kernel (`memory.peak`) non è usato come fabbisogno: è cumulativo dall'avvio del cgroup e può riferirsi a mesi fa o a un limite diverso.

### Metrica

`used_pct` è calcolata su `memory.current` meno la page cache. Lo stesso valore è usato per il fabbisogno, così la percentuale mostrata in GUI coincide con quella su cui il motore decide.

## Licenza

MIT
