package PVE::RAMManager;

# RAM Manager nativo per Proxmox VE: gestione dinamica della RAM dei
# container LXC.
#
# Architettura (nessun backend esterno, nessun proxy, nessun Python):
#   PVE::RAMManager          - stato, configurazione, algoritmo, persistenza
#   PVE::API2::RAMManager    - endpoint nativi /api2/json/rammanager
#   PVE::Service::RAMManager - controller systemd (pve-rammanager)
#
# Regola fondamentale:
#   RAM_OBIETTIVO = RAM_CONSUMATA / (PERCENTUALE_OBIETTIVO / 100)
# La percentuale obiettivo e' liberamente configurabile (default 90%), non
# imposta. Non si regola mai su un singolo campione: servono isteresi,
# stabilita' e intervallo minimo tra modifiche.
#
# Scrittura della memoria: sequenza canonica PVE
#   PVE::LXC::Config->update_pct_config() -> vmconfig_hotplug_pending()
#   -> PVE::LXC::CGroup::change_memory_limit() (scrive memory.high/max)
#   -> write_config() -> update_lxc_config()
# Nessuna scrittura diretta e non coordinata nei cgroup.
#
# Persistenza: la configurazione vive in 'datacenter.cfg' (pmxcfs, cluster
# wide, lock nativo, sopravvive a riavvii e migrazioni) sotto la chiave
# 'rammanager'. PVE::JSONSchema::parse_config tollera e conserva le chiavi
# sconosciute, quindi il file resta pienamente compatibile con PVE.

use strict;
use warnings;

use JSON;
use MIME::Base64;
use Time::HiRes qw(time);

use PVE::Cluster qw(cfs_read_file cfs_write_file cfs_lock_file);
use PVE::INotify;
use PVE::JSONSchema;
use PVE::LXC;
use PVE::LXC::Config;
use PVE::ProcFSTools;
use PVE::SafeSyslog;
use PVE::Tools;

# ---------------------------------------------------------------------------
# Costanti e limiti di sicurezza
# ---------------------------------------------------------------------------
my $PCT_MIN = 5;
my $PCT_MAX = 99;      # mai 100: il cgroup OOM-killerebbe subito
my $TOL_MIN = 0;
my $TOL_MAX = 20;

my $CONFIG_KEY = 'rammanager';

my $MODE_DISABLED = 'disabled';
my $MODE_MONITOR = 'monitor';
my $MODE_APPROVAL = 'approval';
my $MODE_AUTOMATIC = 'automatic';

my $MODES = [$MODE_DISABLED, $MODE_MONITOR, $MODE_APPROVAL, $MODE_AUTOMATIC];
my $METRICS = ['current', 'anon'];

# Profili di orchestrazione: determinano parametri VERIFICABILI, non etichette.
# Ogni profilo e' un insieme di valori che l'amministratore puo' comunque
# sovrascrivere puntualmente (vedi apply_profile()).
my $PROFILES = {
    conservative => {
        label => 'Conservativo',
        values => {
            tolerance_pct => 5,
            max_increase_pct => 5,
            max_decrease_pct => 5,
            host_reserve => 8192,
            stability_samples => 6,
            min_interval => 180,
            poll_interval => 5,
        },
    },
    balanced => {
        label => 'Bilanciato',
        values => {
            tolerance_pct => 3,
            max_increase_pct => 10,
            max_decrease_pct => 10,
            host_reserve => 4096,
            stability_samples => 3,
            min_interval => 60,
            poll_interval => 2,
        },
    },
    aggressive => {
        label => 'Aggressivo',
        values => {
            tolerance_pct => 2,
            max_increase_pct => 20,
            max_decrease_pct => 20,
            host_reserve => 2048,
            stability_samples => 3,
            min_interval => 30,
            poll_interval => 1,
        },
    },
    critical_safe => {
        label => 'Massima sicurezza',
        values => {
            tolerance_pct => 8,
            max_increase_pct => 3,
            max_decrease_pct => 3,
            host_reserve => 16384,
            stability_samples => 10,
            min_interval => 600,
            poll_interval => 10,
        },
    },
    memory_dense => {
        label => 'Densita memoria',
        values => {
            tolerance_pct => 2,
            max_increase_pct => 15,
            max_decrease_pct => 8,
            host_reserve => 1024,
            stability_samples => 4,
            min_interval => 45,
            poll_interval => 2,
        },
    },
    steady_state => {
        label => 'Regime stabile',
        values => {
            tolerance_pct => 6,
            max_increase_pct => 8,
            max_decrease_pct => 4,
            host_reserve => 6144,
            stability_samples => 8,
            min_interval => 300,
            poll_interval => 5,
        },
    },
    burst_tolerant => {
        label => 'Tollerante ai picchi',
        values => {
            tolerance_pct => 12,
            max_increase_pct => 25,
            max_decrease_pct => 5,
            host_reserve => 4096,
            stability_samples => 5,
            min_interval => 120,
            poll_interval => 2,
        },
    },
    reclaim_first => {
        label => 'Recupero prioritario',
        values => {
            tolerance_pct => 4,
            max_increase_pct => 10,
            max_decrease_pct => 25,
            host_reserve => 3072,
            stability_samples => 3,
            min_interval => 60,
            poll_interval => 1,
        },
    },
    night_mode => {
        label => 'Notturno',
        values => {
            tolerance_pct => 7,
            max_increase_pct => 6,
            max_decrease_pct => 12,
            host_reserve => 8192,
            stability_samples => 6,
            min_interval => 240,
            poll_interval => 10,
        },
    },
};

# Priorita': pesano le decisioni di recupero/allocazione.
my $PRIORITIES = {
    critical => { label => 'Critica', weight => 100 },
    high => { label => 'Alta', weight => 70 },
    normal => { label => 'Normale', weight => 40 },
    low => { label => 'Bassa', weight => 10 },
};

my $MIN_STABLE_SAMPLES = 3;

my $defaults = {
    mode => $MODE_DISABLED,
    profile => 'balanced',
    priority => 'normal',
    target_pct => 90,
    tolerance_pct => 3,
    poll_interval => 1,
    min_interval => 60,
    stability_samples => $MIN_STABLE_SAMPLES,
    max_increase_pct => 10,
    max_decrease_pct => 10,
    min_memory => 512,
    max_memory => 0,        # 0 = nessun limite assoluto
    host_reserve => 4096,
    metric => 'current',
    group => '',            # gruppo logico di appartenenza
    weight => 50,           # peso di allocazione 1..100
};

my $overridable = [qw(profile priority target_pct tolerance_pct
    min_interval max_increase_pct max_decrease_pct min_memory max_memory
    host_reserve stability_samples metric group weight)];

# ---------------------------------------------------------------------------
# Persistenza su pmxcfs (datacenter.cfg -> chiave 'rammanager')
# ---------------------------------------------------------------------------
sub empty_config {
    return { global => {}, containers => {}, groups => {} };
}

sub load_config {
    my $dc = cfs_read_file('datacenter.cfg') // {};
    my $raw = $dc->{$CONFIG_KEY};

    # Il valore e' una stringa base64 con il JSON (vedi
    # PVE::DataCenterConfig::pve_verify_rammanager).
    my $decoded = {};
    if (defined $raw && $raw ne '') {
        my $json = eval { MIME::Base64::decode_base64($raw) };
        if (!$@ && defined $json) {
            $decoded = eval { decode_json($json) } // {};
        }
    }
    $decoded = {} if ref($decoded) ne 'HASH';

    my $cfg = empty_config();

    my $g = ref($decoded->{global}) eq 'HASH' ? $decoded->{global} : {};
    foreach my $k (keys %$defaults) {
        $cfg->{global}->{$k} = $g->{$k} if exists $g->{$k};
    }

    my $conts = ref($decoded->{containers}) eq 'HASH'
        ? $decoded->{containers} : {};
    foreach my $vmid (keys %$conts) {
        next if $vmid !~ m/^(\d+)$/;
        my $src = $conts->{$vmid};
        next if ref($src) ne 'HASH';
        my $dst = $cfg->{containers}->{$1} = {};
        foreach my $k (@$overridable, 'enabled') {
            $dst->{$k} = $src->{$k} if exists $src->{$k};
        }
    }

    # Gruppi: { nome => { params..., members => [vmid, ...], quota => MiB } }
    my $groups = ref($decoded->{groups}) eq 'HASH' ? $decoded->{groups} : {};
    foreach my $name (keys %$groups) {
        next if $name !~ m/^[A-Za-z0-9_.-]{1,64}$/;
        my $src = $groups->{$name};
        next if ref($src) ne 'HASH';
        my $dst = $cfg->{groups}->{$name} = {};
        foreach my $k (@$overridable, 'quota', 'label') {
            $dst->{$k} = $src->{$k} if exists $src->{$k};
        }
        # L'appartenenza vive sul container (parametro 'group'), non sul
        # gruppo: una sola fonte di verita', nessuna incoerenza possibile.
    }

    return $cfg;
}

# Modifica atomica della configurazione.
#
# cfs_lock_file() NON e' utilizzabile dal worker pveproxy in questa
# installazione: crea una directory dentro /etc/pve/priv/lock (drwx------,
# solo root); quando il mkdir fallisce NON esegue la callback e NON solleva
# eccezioni (fallimento silenzioso verificato: ran=0).
# Il controller opera solo sul nodo che ospita i container, quindi un lock
# locale su /run e' corretto e sufficiente.
my $LOCK_FILE = '/run/pve-rammanager/config.lock';

# Lock esclusivo basato su mkdir atomico, con timeout.
sub _acquire_lock {
    my ($timeout) = @_;
    $timeout //= 10;

    mkdir '/run/pve-rammanager' if !-d '/run/pve-rammanager';
    my $end = time() + $timeout;
    while (1) {
        return 1 if mkdir $LOCK_FILE;
        die "impossibile acquisire il lock di configurazione\n"
            if time() >= $end;
        select(undef, undef, undef, 0.05);
    }
}

sub _release_lock {
    rmdir $LOCK_FILE if -d $LOCK_FILE;
}

# Rimuove gli override per-container che non divergono dal livello superiore.
#
# Un override che ripete esattamente il valore globale (o di nodo/gruppo) non
# aggiunge informazione e, cosa piu' grave, congela quel container: una
# successiva modifica globale non lo raggiunge piu'. Era la causa della
# dashboard che mostrava "automatico: 190" mentre il globale era 'monitor'.
# 'mode' e 'enabled' non sono mai override di valore: 'mode' e' globale,
# 'enabled' e' opt-in esplicito e resta.
sub prune_redundant_overrides {
    my ($cfg) = @_;

    my $global = normalize_params($cfg->{global}, $defaults);
    my $ct_all = $cfg->{containers} // {};

    foreach my $vmid (keys %$ct_all) {
        my $ct = $ct_all->{$vmid};
        next if ref($ct) ne 'HASH';

        # 'mode' non appartiene al container: eventuale residuo storico va
        # eliminato perche' impedirebbe al controllo globale di agire.
        delete $ct->{mode};

        # Livello di confronto: globale, poi nodo, poi gruppo (se dichiarato).
        my $eff = { %$global };
        my $gname = $ct->{group} // '';
        my $grp = $gname eq '' ? undef : $cfg->{groups}->{$gname};
        if (ref($grp) eq 'HASH') {
            foreach my $k (@$overridable) {
                next if $k eq 'group';
                $eff->{$k} = $grp->{$k} if exists $grp->{$k};
            }
        }

        foreach my $k (@$overridable) {
            next if !exists $ct->{$k};
            if (!exists $eff->{$k}) {
                delete $ct->{$k};
                next;
            }
            my $a = $ct->{$k};
            my $b = $eff->{$k};
            # Confronto numerico quando entrambi sono numerici: evita di
            # mantenere override solo per differenze di rappresentazione.
            my $same = (defined($a) && defined($b)
                && $a =~ m/^-?\d+(?:\.\d+)?$/
                && $b =~ m/^-?\d+(?:\.\d+)?$/)
                ? ($a == $b) : ("$a" eq "$b");
            delete $ct->{$k} if $same;
        }

        # Un container senza override utili non occupa spazio in configurazione.
        if (!keys %$ct) {
            delete $ct_all->{$vmid};
        }
    }

    return $cfg;
}

sub update_config {
    my ($code) = @_;

    my $res;
    my $ok = eval {
        _acquire_lock(10);
        my $dc = cfs_read_file('datacenter.cfg') // {};
        my $cfg = load_config();
        my $ret = $code->($cfg);
        prune_redundant_overrides($cfg);
        $res = $ret if defined $ret;

        my $payload = {
            version => 2,
            global => $cfg->{global},
            containers => $cfg->{containers},
            groups => $cfg->{groups},
        };
        my $json = JSON->new->canonical(1)->encode($payload);
        $dc->{$CONFIG_KEY} = MIME::Base64::encode_base64($json, '');
        cfs_write_file('datacenter.cfg', $dc);
        _release_lock();
        1;
    };
    my $err = $@;
    _release_lock() if $err;

    die "aggiornamento datacenter.cfg fallito: $err\n" if !$ok;

    return $res;
}

# ---------------------------------------------------------------------------
# Validazione e normalizzazione
# ---------------------------------------------------------------------------
sub clamp {
    my ($v, $lo, $hi) = @_;
    return $lo if $v < $lo;
    return $hi if $v > $hi;
    return $v;
}

sub normalize_params {
    my ($src, $base) = @_;
    my $out = { %{ $base // $defaults } };

    foreach my $k (keys %{ $src // {} }) {
        next if !exists $defaults->{$k} && $k ne 'enabled';
        $out->{$k} = $src->{$k};
    }

    # I valori fuori range vengono riportati nei limiti invece di essere
    # rifiutati: un cambio futuro dei limiti non rende invalida la config.
    $out->{target_pct} = clamp($out->{target_pct} + 0, $PCT_MIN, $PCT_MAX);
    $out->{tolerance_pct} = clamp($out->{tolerance_pct} + 0, $TOL_MIN, $TOL_MAX);
    $out->{poll_interval} = clamp(int($out->{poll_interval} // 1), 1, 60);
    $out->{min_interval} = clamp(int($out->{min_interval} // 0), 0, 86400);
    $out->{max_increase_pct} = clamp($out->{max_increase_pct} + 0, 1, 100);
    $out->{max_decrease_pct} = clamp($out->{max_decrease_pct} + 0, 1, 100);
    # 0 = nessun floor di policy: il limite inferiore reale resta la
    # protezione anti-OOM (used + margine) applicata in decide().
    $out->{min_memory} = clamp(int($out->{min_memory} // 0), 0, 1048576);
    $out->{max_memory} = clamp(int($out->{max_memory} // 0), 0, 1048576);
    $out->{host_reserve} = clamp(int($out->{host_reserve} // 0), 0, 262144);
    $out->{stability_samples} = clamp(
        int($out->{stability_samples} // $MIN_STABLE_SAMPLES),
        $MIN_STABLE_SAMPLES, 600,
    );

    my $metric = $out->{metric} // 'current';
    $out->{metric} = $metric eq 'anon' ? 'anon' : 'current';

    my $mode = $out->{mode} // $MODE_DISABLED;
    $out->{mode} = (grep { $_ eq $mode } @$MODES) ? $mode : $MODE_DISABLED;

    $out->{max_memory} = $out->{min_memory}
        if $out->{max_memory} && $out->{max_memory} < $out->{min_memory};

    $out->{enabled} = $out->{enabled} ? 1 : 0 if exists $out->{enabled};

    return $out;
}

# Parametri effettivi con gerarchia a 4 livelli:
#   container > gruppo > nodo > globale > default
# Il livello "nodo" usa $cfg->{nodes}->{$nodename} se presente (le politiche
# locali hanno senso: la riserva host dipende dall'hardware del nodo).
# Restituisce anche la MAPPA DELLE ORIGINI, cosi' la WebGUI puo' mostrare per
# ogni valore da dove proviene e proporre il ripristino dell'ereditarieta'.
sub get_container_params {
    my ($cfg, $vmid, $nodename) = @_;

    my $params = normalize_params($cfg->{global}, $defaults);
    my $source = { $_ => 'global' } for @$overridable;

    # Livello nodo (opzionale)
    if ($nodename && ref($cfg->{nodes}->{$nodename}) eq 'HASH') {
        my $nd = $cfg->{nodes}->{$nodename};
        foreach my $k (@$overridable) {
            if (exists $nd->{$k}) {
                $params->{$k} = $nd->{$k};
                $source->{$k} = 'node';
            }
        }
    }

    my $ct = $cfg->{containers}->{$vmid} // {};

    # Livello gruppo: si applica solo se il container dichiara il gruppo.
    my $gname = $ct->{group} // '';
    my $grp = $gname eq '' ? undef : $cfg->{groups}->{$gname};
    if (ref($grp) eq 'HASH') {
        foreach my $k (@$overridable) {
            # 'group' non e' un parametro di gruppo: e' l'appartenenza.
            next if $k eq 'group';
            if (exists $grp->{$k}) {
                $params->{$k} = $grp->{$k};
                $source->{$k} = 'group';
            }
        }
    }

    # Livello container: vince su tutto, tranne l'appartenenza al gruppo.
    foreach my $k (@$overridable) {
        if (exists $ct->{$k}) {
            $params->{$k} = $ct->{$k};
            $source->{$k} = 'container';
        }
    }

    # 'mode' NON e' un parametro di container: e' un controllo di sicurezza
    # globale. Un override per-container impedirebbe alla modalita' globale
    # (es. passaggio a 'monitor' o 'disabled' per emergenza) di avere effetto
    # su quel container, lasciando il controller attivo contro la volonta'
    # dell'operatore. Eventuali valori storici vengono ignorati e segnalati.
    delete $ct->{mode} if exists $ct->{mode};
    $source->{mode} = 'global';

    $params = normalize_params($params, $defaults);
    $params->{group} = $gname;

    $params->{enabled} = $ct->{enabled} ? 1 : 0;
    $source->{enabled} = exists $ct->{enabled} ? 'container' : 'default';

    return wantarray ? ($params, $source) : $params;
}

sub is_managed {
    my ($params) = @_;
    return 0 if !$params->{enabled};
    return 0 if ($params->{mode} // $MODE_DISABLED) eq $MODE_DISABLED;
    return 1;
}

# ---------------------------------------------------------------------------
# Priorita', profili, quote di gruppo
# ---------------------------------------------------------------------------
sub list_profiles {
    my $out = [];
    foreach my $name (sort keys %$PROFILES) {
        push @$out, {
            name => $name,
            label => $PROFILES->{$name}->{label},
            values => $PROFILES->{$name}->{values},
        };
    }
    return $out;
}

sub list_priorities {
    my $out = [];
    foreach my $name (qw(critical high normal low)) {
        push @$out, {
            name => $name,
            label => $PRIORITIES->{$name}->{label},
            weight => $PRIORITIES->{$name}->{weight},
        };
    }
    return $out;
}

sub priority_weight {
    my ($name) = @_;
    my $p = $PRIORITIES->{$name // 'normal'} // $PRIORITIES->{normal};
    return $p->{weight};
}

# Applica un profilo: restituisce i valori del profilo, pronti per essere
# usati come override. Non scrive nulla (la scrittura la fa il chiamante).
# Espande un profilo nei parametri concreti che rappresenta, mantenendo
# eventuali valori espliciti del chiamante (che hanno precedenza).
# Restituisce {} se il profilo non esiste (nessuna espansione silenziosa).
sub expand_profile {
    my ($name, $explicit) = @_;
    my $vals = profile_values($name);
    return {} if !$vals;

    my $out = { %$vals };
    foreach my $k (keys %{ $explicit // {} }) {
        next if $k eq 'profile';
        $out->{$k} = $explicit->{$k};
    }
    $out->{profile} = $name;
    return $out;
}

sub profile_values {
    my ($name) = @_;
    my $p = $PROFILES->{$name} or return undef;
    return { %{ $p->{values} } };
}

# Quote di gruppo: somma dei limiti massimi dei container del gruppo e
# confronto con la quota dichiarata. Il calcolo e' informativo: serve a
# segnalare in WebGUI i gruppi che eccedono la propria quota.
sub group_usage {
    my ($cfg, $name, $rows) = @_;

    my $grp = $cfg->{groups}->{$name} // {};
    my $quota = $grp->{quota} ? $grp->{quota} + 0 : 0;

    my ($assigned, $used, $count) = (0, 0, 0);
    foreach my $r (@$rows) {
        next if ($r->{group} // '') ne $name;
        $count++;
        $assigned += ($r->{max_mib} // 0);
        $used += ($r->{used_mib} // 0);
    }

    return {
        name => $name,
        label => $grp->{label} // $name,
        quota => $quota,
        assigned_mib => $assigned,
        used_mib => $used,
        containers => $count,
        # over_quota: la somma dei massimi supera la quota dichiarata.
        over_quota => ($quota && $assigned > $quota) ? 1 : 0,
        params => { map { $_ => $grp->{$_} } grep { exists $grp->{$_} } @$overridable },
    };
}

# ---------------------------------------------------------------------------
# Lettura metriche reali (cgroup v2)
# ---------------------------------------------------------------------------
sub parse_memory_stat {
    my ($path) = @_;

    my $res = {};
    my $raw = PVE::Tools::file_get_contents($path);
    foreach my $line (split(/\n/, $raw)) {
        my ($key, $val) = split(/\s+/, $line, 2);
        next if !defined($val);
        $res->{$key} = _num($val);
    }
    return $res;
}

# Contatori di memory.events: formato "chiave valore" una per riga.
# Restituisce un hash con SEMPRE presenti le chiavi note (undef se assenti
# nel file), per distinguere "contatore assente" da "contatore a zero".
# I valori restano distinti: oom, oom_kill e oom_group_kill misurano cose
# diverse e non vanno derivati l'uno dall'altro.
my @EVENT_KEYS = qw(low high max oom oom_kill oom_group_kill sock_throttled);

sub parse_events {
    my ($raw) = @_;

    my $res = {};
    $res->{$_} = undef foreach @EVENT_KEYS;
    return $res if !defined($raw);

    foreach my $line (split(/\n/, $raw)) {
        my ($key, $val) = split(/\s+/, $line, 2);
        next if !defined($val) || $val !~ m/^(\d+)$/;
        $res->{$key} = _num($1);
    }
    return $res;
}

# Il container e' in esecuzione?
# PVE::LXC::is_running usa il socket del monitor, non accessibile dal worker
# pveproxy. In quel contesto si ricorre al cgroup v2: un container attivo ha
# la directory /sys/fs/cgroup/lxc/<vmid> creata e popolata.
sub is_running {
    my ($vmid) = @_;

    # In taint mode il valore puo' provenire da file: senza un intero puro
    # PVE::LXC::check_running (che apre un file) fallisce con
    # "Insecure dependency in sysopen".
    my ($clean) = ("$vmid" =~ m/^(\d+)$/) or return 0;
    $vmid = 0 + $clean;

    my $running = eval { PVE::LXC::check_running($vmid) };
    return 1 if $running;

    my $cg = "/sys/fs/cgroup/lxc/$vmid";
    return -r "$cg/memory.current" && -s "$cg/memory.current" ? 1 : 0;
}

# Converte in numero NON taintato. In taint mode NE' "+ 0" NE' sprintf
# rimuovono il taint: li propagano entrambi (verificato). Solo estrarre le
# cifre con un pattern di cattura produce un valore pulito, perche' il
# match su un'espressione regolare validata e' considerato sicuro.
# Tutti i valori letti dal cgroup passano di qui, cosi' non possono
# trascinare il taint fino alle chiamate PVE che aprono file
# (lock_config, update_pct_config, sysopen).
sub _num {
    my ($v) = @_;
    return 0 if !defined $v;
    # Estrae la PRIMA cifra della stringa: alcuni file contengono piu' campi
    # (es. /proc/uptime = "12345.67 98765.43") e passare la stringa intera a
    # sprintf produce "Argument isn't numeric in sprintf".
    my ($digits) = ("$v" =~ m/^\s*(-?\d+(?:\.\d+)?)/);
    return 0 if !defined $digits;
    # Il match de-tainta; sprintf arrotonda l'eventuale parte decimale.
    my ($int) = (sprintf('%.0f', $digits) =~ m/^(-?\d+)$/);
    return defined($int) ? 0 + $int : 0;
}

# Variante per valori frazionari (PSI avg10, percentuali).
sub _numf {
    my ($v) = @_;
    return 0 if !defined $v;
    my ($num) = ("$v" =~ m/^\s*(-?\d+(?:\.\d+)?)/);
    return 0 if !defined $num;
    my ($f) = (sprintf('%.2f', $num) =~ m/^(-?\d+\.?\d*)$/);
    return defined($f) ? 0 + $f : 0;
}

sub read_memory_stats {
    my ($vmid) = @_;

    # Taint mode: il VMID puo' arrivare da un file di configurazione e
    # finisce in un path che PVE::LXC::CGroup apre con sysopen. Senza un
    # intero puro l'apertura fallisce con "Insecure dependency in sysopen".
    my ($clean) = ("$vmid" =~ m/^(\d+)$/) or return undef;
    $vmid = 0 + $clean;

    # Percorso cgroup v2 del container. Si prova il metodo nativo PVE
    # (PVE::LXC::CGroup) che risolve il path corretto, e in caso di
    # indisponibilita' (es. API nel worker pveproxy, che non ha accesso al
    # socket del monitor LXC) si usa il path standard del cgroup v2.
    my ($path, $ver);
    my $cgroup = eval { PVE::LXC::CGroup->new($vmid) };
    if ($cgroup) {
        ($path, $ver) = eval { $cgroup->get_path('memory', 1) };
    }
    if (!defined $path) {
        my $direct = "/sys/fs/cgroup/lxc/$vmid";
        $path = $direct if -d $direct && -r "$direct/memory.current";
        $ver = 2 if defined $path;
    }
    return undef if !defined $path;

    my $res = { cgroup_version => $ver };
    # NOTA SUL TAINT MODE: "+ 0" NON rimuove il taint, lo propaga. Serve
    # sprintf per ottenere un valore pulito: senza di esso memory.max (letto
    # da file) arrivava a $cur_bytes, poi a decision->{new} e infine al
    # percorso del cgroup, dove sysopen falliva con "Insecure dependency".
    # Il confronto con memory.max usa un pattern numerico esplicito, quindi
    # la conversione e' comunque sicura.
    my $current = PVE::Tools::file_read_firstline("$path/memory.current");
    return undef if !defined($current);
    $res->{used} = _num($current);

    $res->{max} = 'max';
    my $max = PVE::Tools::file_read_firstline("$path/memory.max");
    $res->{max} = _num($max) if defined($max) && $max =~ m/^(\d+)$/;

    my $high = PVE::Tools::file_read_firstline("$path/memory.high");
    $res->{high} = _num($high) if defined($high) && $high =~ m/^(\d+)$/;

    # Picco storico del cgroup: CUMULATIVO dall'avvio del cgroup e non
    # azzerabile via interfaccia. Riportato a solo scopo informativo,
    # NON usato come floor (non confrontabile con l'uso corrente).
    my $peak = PVE::Tools::file_read_firstline("$path/memory.peak");
    $res->{peak} = _num($peak) if defined($peak) && $peak =~ m/^(\d+)$/;

    # Contatori eventi. memoria.events e' CUMULATIVO dall'avvio del cgroup:
    # un valore >0 indica solo che in passato (anche settimane fa) il cgroup
    # ha ucciso processi. Non e' quindi, da solo, un motivo per bloccare
    # per sempre le riduzioni. Il controller confronta il valore con la
    # baseline persistita e blocca solo in presenza di un INCREMENTO.
    #
    # Si leggono TUTTI i contatori disponibili mantenendone la semantica
    # distinta (D02): 'oom' conta gli OOM subiti, 'oom_kill' le terminazioni
    # effettive, 'max'/'high'/'low' la pressione. Non si deriva un valore
    # dall'altro: sono misure diverse e non confrontabili.
    my $ev = eval { PVE::Tools::file_get_contents("$path/memory.events") } // '';
    $res->{events} = parse_events($ev);
    $res->{oom_kill} = $res->{events}->{oom_kill};
    $res->{pressure_max} = $res->{events}->{max};

    # memory.events.local: stessi contatori per il solo livello locale del
    # cgroup, esclusi i figli. Disponibile su cgroup v2; se manca, resta
    # undef e il chiamante deve trattarlo come non disponibile, non come 0.
    my $evl = eval { PVE::Tools::file_get_contents("$path/memory.events.local") };
    $res->{events_local} = parse_events($evl) if defined $evl;

    # Identita' del cgroup (D03): device, inode e ctime permettono di
    # distinguere una generazione da quella successiva quando un container
    # viene distrutto e ricreato con lo stesso VMID. Senza questo confronto
    # i contatori azzerati verrebbero interpretati come delta negativi.
    my @st = eval { stat($path) };
    if (@st) {
        $res->{cgroup_dev} = _num($st[0]);
        $res->{cgroup_inode} = _num($st[1]);
        $res->{cgroup_ctime} = _num($st[10]);
    }

    # Swap del cgroup (se presente): memoria non recuperabile via reclaim.
    my $sw = PVE::Tools::file_read_firstline("$path/memory.swap.current");
    $res->{swap} = _num($sw) if defined($sw) && $sw =~ m/^(\d+)$/;

    # PSI (pressure stall information): "some/full avg10" indicano quanto il
    # cgroup e' rimasto in stallo per memoria. E' un segnale che cattura anche
    # i transitori piu' brevi dell'intervallo di polling, perche' il kernel
    # lo accumula in continuo. Valori alti = il daemon e' gia' in sofferenza.
    my $psi = eval { PVE::Tools::file_get_contents("$path/memory.pressure") } // '';
    if ($psi =~ m/^some\s+avg10=([\d.]+)/m) {
        $res->{psi_some} = _numf($1);
    }
    if ($psi =~ m/^full\s+avg10=([\d.]+)/m) {
        $res->{psi_full} = _numf($1);
    }

    my $stat = eval { parse_memory_stat("$path/memory.stat") };
    if ($stat) {
        $res->{stat} = $stat;
        $res->{anon} = $stat->{anon} // 0;
        $res->{file} = $stat->{file} // 0;
    }
    return $res;
}

sub host_memory {
    # Chiavi reali di PVE::ProcFSTools::read_meminfo(): memtotal/memavailable
    # (in byte). Verificato sulla versione installata (7.0.14-8-pve).
    my $info = PVE::ProcFSTools::read_meminfo();

    # Uptime del nodo in secondi (primo campo di /proc/uptime): alimenta
    # il titolo del pannello "Situazione nodo" (stile riepilogo Redis).
    my $uptime;
    my $up_raw = PVE::Tools::file_read_firstline('/proc/uptime');
    $uptime = _num($up_raw) if defined($up_raw) && $up_raw =~ m/^([\d.]+)/;

    return {
        total => $info->{memtotal},
        available => $info->{memavailable},
        used => $info->{memused},
        uptime => $uptime,
    };
}

# Elenco dei guest noti al cluster, con il nodo che li ospita.
# PVE::Cluster::get_vmlist() restituisce una cache popolata da cfs_update():
# senza il refresh restituisce un hash vuoto (verificato sulla 9.3).
sub guest_list {
    my $vmlist = PVE::Cluster::get_vmlist();
    if (!%{ $vmlist->{ids} // {} }) {
        eval { PVE::Cluster::cfs_update(1) };
        $vmlist = PVE::Cluster::get_vmlist();
    }
    return $vmlist->{ids} // {};
}

sub local_containers {
    my $nodename = PVE::INotify::nodename();
    my $ids = guest_list();
    my $res = [];
    foreach my $vmid (sort { $a <=> $b } keys %$ids) {
        my $d = $ids->{$vmid};
        next if ($d->{type} // '') ne 'lxc';
        next if ($d->{node} // '') ne $nodename;
        push @$res, $vmid;
    }
    return $res;
}

# Metrica coerente tra backend, controller e WebGUI.
# Convenzione PVE (status/current 'mem'): la memoria 'usata' dal guest e'
# memory.current DETRATTA della page cache (memory.stat:file), che e'
# recuperabile e non va contata come impegno reale. Senza questa detrazione
# la WebGUI riportava percentuali gonfiate (es. CT 1006: 98% invece del
# 64.5% reale) e l'orchestratore avrebbe proposto aumenti inutili.
sub used_bytes {
    my ($stats, $metric) = @_;
    # $metric e' opzionale: senza argomento si usa la metrica predefinita
    # (netta della page cache). Il controllo con defined evita il warning
    # "Use of uninitialized value $metric in string eq" che compariva in
    # ogni chiamata a due argomenti, cioe' in tutta la API e nei test.
    $metric = defined $metric ? $metric : '';
    if ($metric eq 'anon' && $stats->{stat}) {
        return $stats->{anon} // 0;
    }
    if ($stats->{stat} && defined $stats->{file}) {
        my $v = ($stats->{used} // 0) - ($stats->{file} // 0);
        return $v if $v > 0;
    }
    return $stats->{used};
}

# ---------------------------------------------------------------------------
# Algoritmo di regolazione (puro, nessun effetto collaterale)
# ---------------------------------------------------------------------------
sub calculate_target {
    my ($used, $target_pct) = @_;
    return undef if !$used || !$target_pct;
    # Un target_pct <= 0 produceva una divisione per zero (target 0) oppure
    # un valore NEGATIVO: con target_pct = -5 e used = 1000 il risultato era
    # -19999 byte, cioe' una memoria negativa propagata al calcolo del target
    # del container. La funzione e' pubblica e viene chiamata anche da
    # API2::RAMManager con valori che non passano da normalize_params(), dove
    # il clamp su PCT_MIN/PCT_MAX e' l'unica difesa.
    return undef if $target_pct <= 0;
    return undef if $target_pct > 100;
    return int($used / ($target_pct / 100) + 0.5);
}

# Allineamento agli 8 MiB usato dalle config LXC.
#
# Il valore va arrotondato PER ECCESSO, come `align` di PVE e come il
# riferimento Python (math.ceil). Con l'arrotondamento al piu' vicino usato
# in precedenza ([int(x/1MiB + 0.5)]) un limite come 1e9 byte all'80%
# finiva a 1192 MiB invece di 1200: 1191.98 veniva arrotondato a 1192, che
# e' gia' multiplo di 8, perdendo gli 8 MiB che il passo successivo avrebbe
# aggiunto. Il container restava sotto il target dichiarato.
sub align_mib {
    my ($bytes) = @_;
    my $mib = int($bytes / (1024 * 1024));
    $mib++ if $mib * 1024 * 1024 < $bytes;   # ceil senza virgola mobile
    $mib = 8 if $mib < 8;
    return int(($mib + 7) / 8) * 8;
}

sub band {
    my ($target_pct, $tolerance_pct) = @_;

    # Limiti fisici della percentuale: la banda va confinata in [0, 100].
    #
    # Senza questo clamp, con target 99 e tolleranza 20 si otteneva
    # [79, 119]: il limite superiore sopra il 100% e' irraggiungibile per
    # definizione, quindi la condizione "sopra la banda" non poteva mai
    # scattare e un container al 100% restava classificato come regolare
    # invece che da aumentare. Il riferimento Python applicava lo stesso
    # clamp (max(0.0, ...) / min(100.0, ...)).
    my $lo = $target_pct - $tolerance_pct;
    my $hi = $target_pct + $tolerance_pct;
    $lo = 0 if $lo < 0;
    $hi = 100 if $hi > 100;
    # Una tolleranza NEGATIVA invertiva la banda: con target 75 e
    # tolleranza -10 si otteneva (85, 65), cioe' minimo MAGGIORE del
    # massimo. Con una banda invertita ogni confronto "sopra/sotto"
    # risponde al contrario e il controller aumenta la memoria quando
    # dovrebbe ridurla (o viceversa).
    # Si normalizza la tolleranza con il valore assoluto (una tolleranza
    # negativa e' priva di senso: la banda e' simmetrica per definizione) e
    # si applica il clamp DOPO, cosi' i limiti fisici valgono sempre.
    my $tol = abs($tolerance_pct // 0);
    # Anche il TARGET va confinato: con target -5 e tolleranza 0 la banda
    # risultava (-5, -5), fuori dall'intervallo fisico [0, 100].
    my $tgt = $target_pct // 0;
    $tgt = 0   if $tgt < 0;
    $tgt = 100 if $tgt > 100;
    my $lo2 = $tgt - $tol;
    my $hi2 = $tgt + $tol;
    $lo2 = 0 if $lo2 < 0;
    $hi2 = 100 if $hi2 > 100;
    ($lo2, $hi2) = ($hi2, $lo2) if $lo2 > $hi2;
    return ($lo2, $hi2);
}

# Margine anti-OOM proporzionale al fabbisogno osservato.
#
# Un valore fisso (es. 96 MiB) e' sufficiente per container capienti ma
# insufficiente per container piccoli con daemon a picco elevato: il CT 1097
# (limite 384 MiB, vextad con picco anon ~374 MiB) e' stato ucciso proprio
# perche' il margine non copriva il transitorio.
#
# Il margine combina una quota del fabbisogno con un pavimento assoluto:
#   margine = max(floor, base * pct)
# in modo che:
#   - container piccoli ricevano un margine relativo utile;
#   - container grandi non ricevano margini sproporzionati;
#   - il pavimento protegga i casi di base molto ridotta.
my $GUARD_FLOOR = 64 * 1024 * 1024;    # 64 MiB (era 128)
my $GUARD_PCT   = 20;                  # 20% del fabbisogno osservato

# Frazione massima del limite occupabile dal margine.
#
# Perche' 1/3: con target 80% e margine 25% sulla base, il floor al punto di
# convergenza vale 0.8*L*1.25 = L. Un margine pari a L/3 lascia esattamente
# quel margine di manovra senza mai superare il limite. Oltre 1/3 il vincolo
# diventa piu' stringente del target stesso e la riduzione e' impossibile.
my $GUARD_MAX_LIMIT_FRACTION = 1 / 3;

# Fattore oltre il quale un picco osservato non descrive piu' il fabbisogno
# corrente ma un'altra fase del daemon.
#
# Giustificazione: il margine di sicurezza e' 25%, quindi un fabbisogno che
# supera di 4x il consumo non recuperabile corrente non e' coperto da nessun
# margine ragionevole: non e' un transitorio (che il margine assorbe) ma una
# misura appartenente a una configurazione o a una fase diversa. Con 4x il
# picco resta comunque utilizzabile per tutti i casi di crescita reale
# osservati (il massimo osservato senza il caso CT 1103 e' 10.5x, i casi
# legitimi stanno sotto 3x).
my $PLAUSIBLE_PEAK_FACTOR = 4;

sub guard_margin {
    my ($base, $limit) = @_;
    $base //= 0;
    my $pct = $base * $GUARD_PCT / 100;
    my $margin = $pct > $GUARD_FLOOR ? $pct : $GUARD_FLOOR;
    # Cap proporzionale al limite: un pavimento pensato per container
    # grandi non deve rendere impossibile ridurre quelli piccoli.
    #
    # Il cap deve garantire che il floor resti COMPATIBILE con un limite
    # che realizzi il target: al punto di convergenza il limite vale
    # base/target, quindi il margine non puo' superare lo spazio che resta
    # sotto quel limite, cioe' base*(1/target - 1) con un piccolo margine
    # di sicurezza. Con target 80% e base 348 MiB: 348*0.25 = 87 MiB, non
    # i 128 del pavimento assoluto (che producevano un floor irraggiungibile).
    #
    # Resta comunque il vincolo a 1/3 del limite corrente, che protegge i
    # casi in cui il limite e' gia' stretto.
    my $t = 1 / $GUARD_MAX_LIMIT_FRACTION;    # 3 -> 1/3
    my $headroom = $base * ($t - 1);          # spazio sotto base*t
    $margin = $headroom if $headroom > 0 && $margin > $headroom;
    if ($limit && $limit > 0) {
        my $cap = $limit * $GUARD_MAX_LIMIT_FRACTION;
        $margin = $cap if $margin > $cap;
    }
    return $margin;
}

# Decisione per un singolo campione.
#   action: none | increase | decrease | skip
sub decide {
    my ($stats, $params, $host_avail, $metric) = @_;

    my $used = used_bytes($stats, $metric);
    my $cur = $stats->{max};
    my $cur_bytes = $cur eq 'max' ? 0 : $cur;

    my $res = { used => $used, current => $cur_bytes };

    if (!$cur_bytes) {
        return { %$res, action => 'skip', state => 'unknown',
                 reason => 'limite RAM non rilevabile' };
    }

    my $used_pct = $used * 100 / $cur_bytes;
    my ($lo, $hi) = band($params->{target_pct}, $params->{tolerance_pct});
    $res->{used_pct} = $used_pct;
    $res->{band} = [$lo, $hi];
    $res->{oom_kill} = $stats->{oom_kill} if defined $stats->{oom_kill};
    # Contatori OOM completi: 'oom' conta gli eventi, 'oom_kill' le
    # terminazioni effettive. Esposti alla UI per la colonna "OOM".
    if ($stats->{events}) {
        $res->{oom} = $stats->{events}->{oom}
            if defined $stats->{events}->{oom};
        $res->{oom_kill} = $stats->{events}->{oom_kill}
            if defined $stats->{events}->{oom_kill};
    }
    # Delti rispetto alla baseline, quando disponibili: e' il dato che dice
    # se il container ha subito OOM di recente. Il valore cumulativo da solo
    # non lo puo' dire (un container vecchio puo' avere oom=472 tutti
    # storici).
    if (defined $params->{delta_oom}) {
        $res->{delta_oom} = _num($params->{delta_oom});
    }
    if (defined $params->{delta_oom_kill}) {
        $res->{delta_oom_kill} = _num($params->{delta_oom_kill});
    }
    $res->{pressure_max} = $stats->{pressure_max}
        if defined $stats->{pressure_max};
    $res->{peak} = $stats->{peak} if defined $stats->{peak};

    if ($used_pct >= $lo && $used_pct <= $hi) {
        return { %$res, action => 'none', state => 'regular',
                 reason => 'consumo nella banda' };
    }

    my $dir = $used_pct > $hi ? 'increase' : 'decrease';
    my $wanted = calculate_target($used, $params->{target_pct});
    if (!defined $wanted) {
        return { %$res, action => 'skip', state => 'unknown',
                 reason => 'consumo nullo' };
    }

    my $cap = $cur_bytes
        * ($dir eq 'increase'
            ? $params->{max_increase_pct}
            : $params->{max_decrease_pct}) / 100;
    my $new = $dir eq 'increase'
        ? ($wanted > $cur_bytes + $cap ? $cur_bytes + $cap : $wanted)
        : ($wanted < $cur_bytes - $cap ? $cur_bytes - $cap : $wanted);

    my $min_bytes = $params->{min_memory} * 1024 * 1024;
    $new = $min_bytes if $min_bytes && $new < $min_bytes;
    if ($params->{max_memory}) {
        my $max_bytes = $params->{max_memory} * 1024 * 1024;
        $new = $max_bytes if $new > $max_bytes;
    }

    # MemAvailable include gia' la RAM dei container: il budget e'
    # available - riserva. Se non basta, si cresce solo di quanto consente.
    if ($dir eq 'increase' && defined $host_avail) {
        my $budget = $host_avail - $params->{host_reserve} * 1024 * 1024;
        my $delta = $new - $cur_bytes;
        if ($delta > $budget) {
            my $allowed = $cur_bytes + ($budget > 0 ? $budget : 0);
            if ($allowed <= $cur_bytes) {
                return {
                    %$res, action => 'skip', state => 'blocked_policy',
                    reason => "RAM host insufficiente (riserva $params->{host_reserve} MiB)",
                };
            }
            $new = $allowed;
        }
    }

    # Protezione anti-OOM: mai ridurre sotto il consumo reale + margine.
    # Floor DINAMICO per container (non un minimo globale fisso):
    #   base = max(memory.current, anon, picco recente osservato).
    #
    # memory.peak e' CUMULATIVO dall'avvio del cgroup e puo' risalire a
    # settimane prima, quando il limite era diverso: per questo NON entra
    # nel floor (D04). Serve solo come indicatore informativo in $res.
    #
    # La base OOM viene decisa dal chiamante e arriva in {oom_state}:
    #   storico   -> il container ha OOM passati ma nessun nuovo evento
    #   nuovo     -> incremento reale: riduzione vietata
    #   non_verificabile -> contatori inattendibili: trattato come nuovo
    #   rigenerato/nessuna_baseline -> nessun OOM da temere
    my $oom_state = $params->{oom_state} // '';
    my $oom_block = defined $params->{oom_block} ? $params->{oom_block}
        : (($oom_state eq 'nuovo' || $oom_state eq 'non_verificabile') ? 1 : 0);
    # OOM storico accertato: il container ha gia' ucciso processi in passato
    # (contatore cumulativo > 0 nella baseline) e questo va considerato nel
    # fabbisogno, non ignorato.
    my $oom_historic = ($oom_state eq 'storico') ? 1 : 0;
    $res->{oom_state} = $oom_state if $oom_state ne '';

    # Pressione pre-OOM: 'max' conta le reclaim dirette. Il confronto e' su
    # incremento rispetto alla baseline persistita, non sul cumulativo.
    my $press_now = $stats->{pressure_max} // 0;
    my $press_prev = $params->{pressure_baseline};
    my $press_new = (defined($press_prev) && $press_now > $press_prev) ? 1 : 0;

    if ($dir eq 'decrease') {
        if ($oom_block) {
            return {
                %$res, action => 'none', state => 'protected_oom',
                oom_new => 1,
                reason => $params->{oom_reason}
                    // sprintf('protezione OOM: nuovi eventi (%s)',
                              $oom_state),
            };
        }
        # PSI: stall significativo per memoria anche senza OOM. Indica che il
        # daemon sta gia' pagando la pressione; ridurre peggiorerebbe.
        if (($stats->{psi_some} // 0) >= 10) {
            return {
                %$res, action => 'none', state => 'protected_policy',
                reason => sprintf(
                    'pressione memoria elevata (PSI some avg10=%.1f%%): riduzione sospesa',
                    $stats->{psi_some}),
            };
        }
        if ($press_new) {
            return {
                %$res, action => 'none', state => 'protected_oom',
                pressure_new => 1, pressure_max => $press_now,
                reason => sprintf(
                    'pressione memoria: %d nuovi eventi "max" (%d -> %d), riduzioni sospese',
                    $press_now - $press_prev, $press_prev, $press_now),
            };
        }
        # Fabbisogno osservato: il massimo tra uso netto, memoria anonima
        # (non recuperabile) e picco recente misurato dal controller.
        # memory.peak cumulativo e' ESCLUSO dal floor (D04).
        #
        # IMPORTANTE: la base deve usare la STESSA metrica di $used_pct
        # (cioe' used_bytes($stats,$metric), che con metric=current sottrae
        # page cache). Usare $stats->{used} grezzo rendeva il floor
        # incoerente con la percentuale mostrata in GUI: CT 1074 appariva
        # al 30% ma veniva valutato sull'86% (cache inclusa), restando
        # bloccato per sempre.
        my $base = $used // 0;
        $base = $stats->{anon}
            if defined($stats->{anon}) && $stats->{anon} > $base;
        my $recent = $params->{recent_peak} // 0;
        $base = $recent if $recent > $base;

        # Picco OSSERVATO dal controller (peak_abs persistito): rappresenta
        # il massimo realmente misurato mentre il servizio seguiva questo
        # container, quindi ha un orizzonte temporale noto. E' diverso da
        # memory.peak del kernel, che e' cumulativo dall'avvio del cgroup e
        # puo' riferirsi a mesi fa, a un limite diverso o a una fase di
        # inizializzazione non ripetibile.
        #
        # V21: il picco entra nel fabbisogno SOLO se il container ha una
        # storia OOM reale E se il picco osservato e' plausibile rispetto
        # al consumo attuale. Un picco di 11x l'anon corrente (CT 1103)
        # appartiene a un'altra fase del daemon: usarlo come fabbisogno
        # corrente morte_il container per sempre.
        my $obs_peak = $params->{observed_peak} // 0;
        $res->{observed_peak} = $obs_peak if $obs_peak > 0;
        if ($obs_peak > 0) {
            # Il controller ha una misura temporale propria: e' la fonte
            # preferita. Il picco del kernel non viene usato perche' non
            # confrontabile con l'osservazione corrente.
            my $anon_now = $stats->{anon} // 0;
            my $ref = $anon_now > $base ? $anon_now : $base;
            if ($obs_peak > $ref * $PLAUSIBLE_PEAK_FACTOR) {
                # Picco osservato troppo distante dal consumo corrente:
                # appartiene a un'altra fase del daemon. Non determina il
                # fabbisogno, ma resta registrato come informazione.
                $res->{floor_source} = 'observed_peak_not_plausible';
                $res->{peak_ignored} = $obs_peak;
            } elsif ($obs_peak > $base) {
                $base = $obs_peak;
                $res->{floor_source} = 'observed_peak';
            } else {
                $res->{floor_source} = 'current';
            }
        } elsif ($oom_historic && ($stats->{peak} // 0) > $cur_bytes) {
            # Nessun picco osservato dal controller (primo avvio dopo deploy,
            # baseline appena creata) ma il kernel riporta un picco oltre il
            # limite: e' l'unica prova disponibile di sofferenza accertata.
            # Si mantiene la protezione e si dichiara la provenienza. Al
            # primo campione utile il controller sostituira' questo valore
            # con la propria misura temporale.
            $base = $stats->{peak};
            $res->{floor_source} = 'kernel_peak_no_history';
        } elsif ($oom_historic) {
            $res->{floor_source} = 'current';
        }

        my $margin = guard_margin($base, $cur_bytes);
        my $floor = $base + $margin;
        $res->{used_req} = $base;
        $res->{margin} = $margin;
        $res->{floor} = $floor;
        $res->{recent_peak} = $recent;
        $res->{oom_historic} = $oom_historic if $oom_historic;
        $res->{peak} = $stats->{peak} if defined $stats->{peak};
        if ($new < $floor) {
            $new = $floor;
        }
        if ($new >= $cur_bytes) {
            # Il floor supera il limite corrente: la riduzione e' impossibile.
            # E' uno stato DISTINTO dal consumo in banda (D05): il container
            # non e' regolare, e' vincolato da un limite troppo stretto per il
            # suo fabbisogno. Lo stato e' rivalutato a ogni ciclo, quindi si
            # sblocca da solo appena base o limite cambiano.
            my $blocked_reason = 'blocked_floor';
            if ($new == $cur_bytes) {
                $blocked_reason = 'blocked_floor';
            }
            return {
                %$res, action => 'none', state => 'blocked_floor',
                reason => sprintf(
                    'floor %.0f MiB >= limite %.0f MiB (base %.0f + margine %.0f): riduzione impossibile finche il fabbisogno non cala',
                    $floor / 1048576, $cur_bytes / 1048576,
                    $base / 1048576, $margin / 1048576),
            };
        }
    }

    $new = align_mib($new) * 1024 * 1024;
    if (abs($new - $cur_bytes) < 8 * 1024 * 1024) {
        return {
            %$res, action => 'none', state => 'regular',
            reason => "variazione inferiore all'allineamento (8 MiB)",
        };
    }

    # De-taint: $new deriva da $stats->{max} e in taint mode il valore e'
    # "sporco". Se raggiunge il percorso del cgroup
    # (apply_memory -> update_pct_config -> sysopen) Perl rifiuta con
    # "Insecure dependency in sysopen". _num estrae le cifre con un
    # pattern di cattura, l'unico modo per ottenere un valore pulito.
    return { %$res, action => $dir, state => $dir,
             new => _num($new), new_mib => _num($new / 1048576) };
}

# ---------------------------------------------------------------------------
# Piano di orchestrazione elastica (multi-container, deterministico)
#
# Differenza rispetto a decide():
#   decide()  ragiona su UN container isolato (regolazione percentuale).
#   plan()    ragiona sull'INSIEME: capisce chi ha bisogno di memoria, chi ne
#             ha in eccesso, e propone uno scambio rispettando priorita',
#             limiti, quota host e sicurezza anti-OOM.
#
# Regole applicate (deterministiche e spiegabili, nessun algoritmo opaco):
#   1. I container sono elaborati in ordine di PRIORITA' decrescente, poi di
#      peso decrescente, poi per VMID (ordine stabile).
#   2. Ogni container riceve prima la propria decisione percentuale.
#   3. Le richieste di aumento vengono servite SOLO con memoria realmente
#      disponibile sul nodo (available - host_reserve).
#   4. Se il budget non basta, si libera memoria dai container a priorita' piu'
#      bassa che hanno RAM assegnata ma non utilizzata (reclaim), mai sotto il
#      loro minimo e mai sotto il consumo reale + margine anti-OOM.
#   5. Un container critico non perde memoria a favore di uno a priorita' piu'
#      bassa, anche se quest'ultimo e' sotto pressione.
#   6. Ogni voce del piano riporta il motivo: la WebGUI lo mostra in anteprima.
#
# Input:  $rows    array di { vmid, params, stats } (params gia' risolti)
#         $host    { available => bytes, total => bytes }
# Output: { entries => [...], summary => {...} }
# ---------------------------------------------------------------------------
sub plan {
    my ($rows, $host) = @_;

    my $MIB = 1024 * 1024;
    my $avail = ($host->{available} // 0);

    # Ordinamento stabile per priorita' / peso / vmid.
    my @ordered = sort {
           priority_weight($b->{params}->{priority})
        <=> priority_weight($a->{params}->{priority})
            || ($b->{params}->{weight} // 50) <=> ($a->{params}->{weight} // 50)
            || $a->{vmid} <=> $b->{vmid}
    } @$rows;

    my $entries = [];
    my %byvmid;

    # Prima passata: decisione locale per ciascun container.
    foreach my $row (@ordered) {
        my $vmid = $row->{vmid};
        my $params = $row->{params};
        my $stats = $row->{stats};

        my $d = eval { decide($stats, $params, undef, $params->{metric}) }
            // { action => 'skip', reason => 'metriche non disponibili' };

        my $entry = {
            vmid => $vmid,
            name => $row->{name},
            node => $row->{node},
            group => $params->{group} // '',
            priority => $params->{priority},
            weight => $params->{weight},
            mode => $params->{mode},
            current_mib => int(($d->{current} // 0) / $MIB + 0.5),
            used_mib => int(($d->{used} // 0) / $MIB + 0.5),
            # Precisione uniforme con /status (D13).
            used_pct => defined $d->{used_pct}
                ? sprintf('%.2f', $d->{used_pct}) + 0 : undef,
            action => $d->{action},
            # Stato esplicito (D06): la UI non deve dedurre il blocco
            # dall'azione, che resta 'none' anche quando c'e' una protezione.
            state => $d->{state} // 'unknown',
            oom_state => $d->{oom_state},
            # Contatori OOM del cgroup. Sono CUMULATIVI dall'avvio del
            # cgroup: il valore assoluto dice "quanti OOM da quando il
            # container esiste", non "quanti ne ha subiti di recente".
            # L'operatore ha bisogno di entrambe le letture, quindi la UI
            # mostra oom_kill (terminazioni reali) e il delta rispetto alla
            # baseline, che e' l'unico dato utile per capire se il problema
            # e' attuale.
            oom => defined $d->{oom} ? _num($d->{oom}) : undef,
            oom_kill => defined $d->{oom_kill} ? _num($d->{oom_kill}) : undef,
            delta_oom => defined $d->{delta_oom} ? _num($d->{delta_oom}) : undef,
            delta_oom_kill => defined $d->{delta_oom_kill}
                ? _num($d->{delta_oom_kill}) : undef,
            # floor e fabbisogno: servono alla UI per spiegare il blocco.
            # floor_source indica la provenienza del fabbisogno (consumo
            # corrente, picco osservato dal controller, picco kernel al
            # primo avvio) cosi' la UI puo' spiegare la causa.
            floor_source => $d->{floor_source},
            floor_mib => $d->{floor} ? int($d->{floor} / $MIB + 0.5) : undef,
            used_req_mib => $d->{used_req} ? int($d->{used_req} / $MIB + 0.5) : undef,
            target_mib => $d->{new_mib},
            reason => $d->{reason},
            funded => 0,
            reclaimed => 0,
            # dato interno per il reclaim, rimosso prima di uscire
            _params => $params,
        };
        push @$entries, $entry;
        $byvmid{$vmid} = $entry;
    }

    # Budget disponibile per gli aumenti, al netto della riserva host.
    # La riserva piu' alta fra le varie politiche e' quella che protegge
    # di piu' l'host: la usiamo come vincolo globale del nodo.
    my $reserve_mib = 0;
    foreach my $row (@ordered) {
        my $r = $row->{params}->{host_reserve} // 0;
        $reserve_mib = $r if $r > $reserve_mib;
    }
    my $budget = $avail - $reserve_mib * $MIB;
    $budget = 0 if $budget < 0;

    my $granted = 0;
    my $reclaimed_total = 0;

    # Seconda passata: finanzia gli aumenti, prima con il budget libero,
    # poi recuperando memoria dai container a priorita' piu' bassa.
    foreach my $entry (@$entries) {
        next if $entry->{action} ne 'increase';
        next if !defined $entry->{target_mib};

        my $need = ($entry->{target_mib} - $entry->{current_mib}) * $MIB;
        next if $need <= 0;

        if ($budget >= $need) {
            $budget -= $need;
            $granted += $need;
            $entry->{funded} = 1;
            next;
        }

        # Reclaim: cerca container meno prioritari con RAM non utilizzata.
        my $my_prio = priority_weight($entry->{priority});
        my $still = $need - $budget;

        foreach my $victim (@$entries) {
            last if $still <= 0;
            next if $victim->{vmid} == $entry->{vmid};
            next if $victim->{action} eq 'increase';
            next if priority_weight($victim->{priority}) >= $my_prio;
            next if $victim->{mode} eq $MODE_MONITOR;

            my $vparams = $victim->{_params};
            my $used = $victim->{used_mib};
            my $cur = $victim->{current_mib};
            my $min = $vparams ? ($vparams->{min_memory} // 0) : 0;
            my $safe = $used + 128;              # margine anti-OOM in MiB
            $safe = $min if $min > $safe;
            my $room = $cur - $safe;
            next if $room <= 0;

            my $take = $room * $MIB;
            $take = $still if $take > $still;
            my $take_mib = int($take / $MIB + 0.5);
            next if $take_mib < 8;

            $victim->{action} = 'decrease';
            $victim->{target_mib} = $cur - $take_mib;
            $victim->{reason} = sprintf(
                'memoria recuperata per CT %d (priorita %s > %s)',
                $entry->{vmid}, $entry->{priority}, $victim->{priority},
            );
            $victim->{reclaimed} = $take_mib;
            $still -= $take_mib * $MIB;
            $reclaimed_total += $take_mib * $MIB;
            $budget += $take_mib * $MIB;
        }

        my $give = $need < $budget ? $need : $budget;
        if ($give > 0) {
            my $give_mib = int($give / $MIB + 0.5);
            $entry->{target_mib} = $entry->{current_mib} + $give_mib;
            $entry->{funded} = 1;
            $entry->{reason} //= 'fondi disponibili sul nodo';
            $budget -= $give_mib * $MIB;
            $granted += $give_mib * $MIB;
        } else {
            $entry->{action} = 'blocked';
            $entry->{target_mib} = undef;
            $entry->{reason} = 'RAM host insufficiente: nessun container '
                . 'a priorita inferiore con memoria recuperabile';
        }
    }

    # Le riduzioni gia' presenti (decise localmente) non consumano budget.
    my $changes = 0;
    foreach my $e (@$entries) {
        $changes++ if $e->{action} eq 'increase' || $e->{action} eq 'decrease';
    }

    # Rimuove i dati interni prima di restituire il piano.
    delete $_->{_params} for @$entries;

    return {
        entries => $entries,
        summary => {
            available_mib => int($avail / $MIB + 0.5),
            reserve_mib => $reserve_mib,
            budget_mib => int($budget / $MIB + 0.5),
            granted_mib => int($granted / $MIB + 0.5),
            reclaimed_mib => int($reclaimed_total / $MIB + 0.5),
            changes => $changes,
            blocked => scalar(grep { $_->{action} eq 'blocked' } @$entries),
        },
    };
}

# ---------------------------------------------------------------------------
# Stato runtime del controller
#
# Il daemon e l'API sono processi DISTINTI: lo stato non puo' vivere nella
# memoria del processo. Il controller pubblica lo stato in /run (tmpfs,
# locale al nodo, azzerato al riavvio) e l'API lo legge da li'.
# I dati sono puramente runtime: nessuna sincronizzazione cluster necessaria,
# perche' il controller gira solo sul nodo che ospita i container.
# ---------------------------------------------------------------------------
sub iso_time {
    my ($t) = @_;
    return undef if !$t;
    my @tm = localtime($t);
    return sprintf(
        "%04d-%02d-%02d %02d:%02d:%02d",
        $tm[5] + 1900, $tm[4] + 1, $tm[3], $tm[2], $tm[1], $tm[0],
    );
}

my $STATE_FILE = '/run/pve-rammanager/state.json';

sub publish_state {
    my ($vmid, $state) = @_;

    my $dir = '/run/pve-rammanager';
    mkdir $dir if !-d $dir;
    return 0 if !-d $dir;

    my $all = read_state();
    $all->{$vmid} = {
        state => $state->{state},
        reason => $state->{reason},
        ts => $state->{ts},
        ts_iso => iso_time($state->{ts}),
        last_change => $state->{last_change},
        last_change_iso => iso_time($state->{last_change}),
        decision => $state->{decision},
    };

    my $tmp = "$STATE_FILE.$$";
    PVE::Tools::file_set_contents($tmp, JSON->new->canonical(1)->encode($all));
    rename($tmp, $STATE_FILE) or do {
        unlink $tmp;
        return 0;
    };
    return 1;
}

sub read_state {
    my $raw = eval { PVE::Tools::file_get_contents($STATE_FILE) };
    return {} if !$raw;
    my $data = eval { decode_json($raw) };
    return ref($data) eq 'HASH' ? $data : {};
}

sub reset_runtime {
    # Lo stato e' su disco: alla partenza del daemon si riparte puliti.
    # Il file contiene SOLO lo stato volatile del ciclo (ultima decisione),
    # non la baseline OOM che vive in $OOM_FILE ed e' persistente.
    unlink $STATE_FILE if -f $STATE_FILE;
}

# ---------------------------------------------------------------------------
# Baseline OOM persistente (D01)
#
# I contatori di memory.events sono cumulativi dalla creazione del cgroup e
# non si azzerano. Per distinguere un OOM storico da uno NUOVO serve una
# baseline: il valore dei contatori al momento in cui abbiamo iniziato a
# osservare il container. Questa baseline NON puo' vivere in memoria ne' in
# /run: deve sopravvivere ai riavvii del servizio, altrimenti un OOM
# avvenuto mentre il servizio era fermo diventerebbe la nuova baseline e
# sparirebbe per sempre.
#
# Formato versionato, con identita' del cgroup per riconoscere le
# generazioni (D03). Scrittura atomica via file temporaneo + rename.
# ---------------------------------------------------------------------------
my $OOM_FILE = '/var/lib/pve-rammanager/oom-baseline.json';
my $OOM_SCHEMA = 1;
my $OOM_DIR = '/var/lib/pve-rammanager';
my $PEAK_FILE = '/var/lib/pve-rammanager/peak-window.json';
my $PEAK_SCHEMA = 1;
my $PEAK_WINDOW = 900;                 # 15 minuti
# Picco osservato persistente: oltre 2 ore senza essere ritoccato il valore
# non descrive piu' il fabbisogno e viene ignorato. Sono 240 cicli a 30 s.
my $PEAK_OBS_TTL = 7200;
# Dopo 240 cicli consecutivi sotto il picco il valore viene eliminato
# (in aggiunta al decadimento dell'1% per ciclo).
my $PEAK_DECAY_HITS = 240;
# Accessor per i test: permettono di redirigere i percorsi su una directory
# temporanea senza toccare lo stato reale del nodo.
sub _oom_file { return $OOM_FILE }
sub _oom_dir { return $OOM_DIR }
sub _peak_file { return $PEAK_FILE }
sub _set_paths_for_test {
    my ($dir, $oom, $peak) = @_;
    $OOM_DIR = $dir if defined $dir;
    $OOM_FILE = $oom if defined $oom;
    $PEAK_FILE = $peak if defined $peak;
}

# Contatori della baseline. oom/oom_kill/max mantengono la semantica
# distinta del kernel: non vengono derivati l'uno dall'altro.
my @OOM_FIELDS = qw(oom oom_kill pressure_max);

sub load_oom_baseline {
    my $raw = eval { PVE::Tools::file_get_contents($OOM_FILE) };    my $res = { version => $OOM_SCHEMA, containers => {}, status => 'absent',
                error => undef };

    return $res if !defined($raw) || $raw eq '';

    my $data = eval { decode_json($raw) };
    if (!ref($data) || ref($data) ne 'HASH') {
        $res->{status} = 'corrupt';
        $res->{error} = 'JSON non valido';
        return $res;
    }
    if (!defined($data->{version}) || $data->{version} + 0 != $OOM_SCHEMA) {
        $res->{status} = 'incompatible';
        $res->{error} = 'schema ' . ($data->{version} // 'assente');
        return $res;
    }
    if (ref($data->{containers}) ne 'HASH') {
        $res->{status} = 'corrupt';
        $res->{error} = 'sezione containers non valida';
        return $res;
    }
    $res->{containers} = $data->{containers};
    $res->{status} = 'ok';
    return $res;
}

# Scrittura atomica: file temporaneo nella stessa directory + rename().
# Un crash a meta' scrittura lascia il file precedente intatto.
sub save_oom_baseline {
    my ($baseline) = @_;

    mkdir $OOM_DIR if !-d $OOM_DIR;
    return 0 if !-d $OOM_DIR;

    $baseline->{version} = $OOM_SCHEMA;
    my $json = JSON->new->canonical(1)->encode({
        version => $OOM_SCHEMA,
        containers => $baseline->{containers},
    });

    my $tmp = "$OOM_FILE.tmp.$$";
    my $ok = eval {
        PVE::Tools::file_set_contents($tmp, $json, 0600);
        1;
    };
    if (!$ok) {
        unlink $tmp;
        return 0;
    }
    if (!rename($tmp, $OOM_FILE)) {
        unlink $tmp;
        return 0;
    }
    chmod 0600, $OOM_FILE;
    return 1;
}

# Azzera la baseline OOM di uno o tutti i container.
#
# Serve quando l'operatore ha preso atto degli OOM passati e vuole che il
# contatore riparta da zero: senza questo, un container con 472 OOM storici
# resta per sempre classificato come "storico" e i delta continuano a
# riferirsi a un passato che non interessa piu'.
#
# Semantica:
#   - con $vmid: rimuove la sola entry di quel container. Al prossimo ciclo
#     il controller ne ricrea una con i valori correnti, quindi delta = 0 e
#     stato 'storico' (non 'nuovo': gli OOM gia' avvenuti non sono nuovi).
#   - senza $vmid: svuota l'intera sezione containers.
#
# NON tocca il cgroup ne' i contatori del kernel: azzera solo il punto di
# riferimento, che e' l'unica cosa che il programma possiede. Azzerare
# memory.events non e' possibile (e' cumulativo di kernel).
sub reset_oom_baseline {
    my ($vmid) = @_;

    my $baseline = load_oom_baseline();
    my $removed = 0;

    if (defined $vmid) {
        my ($clean) = ("$vmid" =~ m/^(\d+)$/) or return 0;
        $vmid = 0 + $clean;
        if (exists $baseline->{containers}->{$vmid}) {
            delete $baseline->{containers}->{$vmid};
            $removed = 1;
        }
    } else {
        $removed = scalar(keys %{ $baseline->{containers} });
        $baseline->{containers} = {};
    }

    return 0 if !save_oom_baseline($baseline);
    return $removed;
}

# Valuta lo stato OOM di un container confrontando le misure correnti con
# la baseline persistita. Restituisce uno dei casi A-E di V19:
#   storico          OOM presente ma gia' nella baseline
#   nuovo            incremento reale osservato
#   non_verificabile contatori mancanti o non attendibili (caso C)
#   nessuna_baseline nessuna entry per questo container (caso D)
#   rigenerato       cgroup ricreato: identita' diversa (caso E)
# In caso di rigenerazione la baseline precedente viene conservata in
# 'previous' e ne viene creata una nuova: mai un delta negativo, mai un
# falso positivo o falso negativo.
sub evaluate_oom_state {
    my ($stats, $baseline, $vmid) = @_;

    my $cur = {
        oom => $stats->{events} ? $stats->{events}->{oom} : undef,
        oom_kill => $stats->{events} ? $stats->{events}->{oom_kill} : undef,
        pressure_max => $stats->{events} ? $stats->{events}->{max} : undef,
    };

    # Caso C: il kernel non espone i contatori (cgroup assente o non leggibile).
    if (!defined($cur->{oom_kill}) || !defined($cur->{oom})) {
        return { state => 'non_verificabile', reason => 'contatori assenti',
                 delta_oom => undef, delta_oom_kill => undef };
    }

    my $id = {
        inode => $stats->{cgroup_inode},
        dev => $stats->{cgroup_dev},
        ctime => $stats->{cgroup_ctime},
    };

    # Caso D: nessuna baseline per questo VMID.
    my $prev = $baseline->{containers}->{$vmid};
    if (!$prev) {
        return {
            state => 'nessuna_baseline',
            reason => 'prima osservazione',
            delta_oom => undef, delta_oom_kill => undef,
            new_entry => _oom_entry($cur, $id),
        };
    }

    # Caso E: identita' del cgroup diversa -> nuova generazione.
    # Il ctime e' la prova piu' affidabile (cambia alla ricreazione); l'inode
    # puo' essere riusato dal filesystem, il ctime no.
    my $same_cgroup = 1;
    if (defined($prev->{cgroup_ctime}) && defined($id->{ctime})) {
        $same_cgroup = 0 if $prev->{cgroup_ctime} != $id->{ctime};
    } elsif (defined($prev->{cgroup_inode}) && defined($id->{inode})) {
        $same_cgroup = 0 if $prev->{cgroup_inode} != $id->{inode};
    } elsif (defined($prev->{cgroup_dev}) && defined($id->{dev})) {
        $same_cgroup = 0 if $prev->{cgroup_dev} != $id->{dev};
    }

    if (!$same_cgroup) {
        my $entry = _oom_entry($cur, $id);
        $entry->{previous} = $prev;
        return {
            state => 'rigenerato',
            reason => 'cgroup ricreato: identita diversa',
            delta_oom => undef, delta_oom_kill => undef,
            new_entry => $entry,
        };
    }

    # Contatori mancanti nella baseline: non confrontabile.
    foreach my $f (@OOM_FIELDS) {
        if (!defined($prev->{$f})) {
            return { state => 'non_verificabile',
                     reason => "baseline priva di $f",
                     delta_oom => undef, delta_oom_kill => undef,
                     new_entry => _oom_entry($cur, $id) };
        }
    }

    # Delta: i contatori sono monotoni. Un valore inferiore indica un
    # azzeramento non rilevato dall'identita' (es. ctime non disponibile):
    # va trattato come rigenerazione, non come delta negativo.
    my $d_oom = $cur->{oom} - $prev->{oom};
    my $d_kill = $cur->{oom_kill} - $prev->{oom_kill};
    my $d_press = $cur->{pressure_max} - $prev->{pressure_max};

    if ($d_oom < 0 || $d_kill < 0 || $d_press < 0) {
        my $entry = _oom_entry($cur, $id);
        $entry->{previous} = $prev;
        return { state => 'rigenerato',
                 reason => 'contatori decrementati: cgroup ricreato',
                 delta_oom => undef, delta_oom_kill => undef,
                 new_entry => $entry };
    }

    my $entry = _oom_entry($cur, $id);
    $entry->{first_seen} = $prev->{first_seen} // $prev->{ts};
    $entry->{baseline_since} = $prev->{baseline_since} // $prev->{ts};

    if ($d_oom > 0 || $d_kill > 0) {
        return {
            state => 'nuovo',
            reason => sprintf('nuovi eventi OOM (oom +%d, oom_kill +%d)',
                              $d_oom, $d_kill),
            delta_oom => $d_oom, delta_oom_kill => $d_kill,
            new_entry => $entry,
        };
    }

    # Caso A: nessun incremento; la baseline conserva il valore piu' vecchio.
    $entry->{oom} = $prev->{oom};
    $entry->{oom_kill} = $prev->{oom_kill};
    $entry->{pressure_max} = $prev->{pressure_max};
    return {
        state => 'storico',
        reason => 'nessun nuovo evento OOM',
        delta_oom => 0, delta_oom_kill => 0,
        new_entry => $entry,
        oom_historic => ($prev->{oom_kill} // 0) > 0 ? 1 : 0,
    };
}

sub _oom_entry {
    my ($cur, $id) = @_;

    return {
        oom => $cur->{oom},
        oom_kill => $cur->{oom_kill},
        pressure_max => $cur->{pressure_max},
        cgroup_inode => $id->{inode},
        cgroup_dev => $id->{dev},
        cgroup_ctime => $id->{ctime},
        ts => time(),
        baseline_since => time(),
    };
}

# ---------------------------------------------------------------------------
# Picco recente persistente (D14)
#
# La finestra mobile del picco recente vive nel processo del controller e si
# azzera al riavvio. Questo file la conserva, cosi' dopo un restart il
# controller non riparte con "nessun picco" e non rischia di considerare
# sicura una riduzione che i campioni precedenti avevano escluso.
#
# Non si usa memory.peak del kernel: quello e' cumulativo dall'avvio del
# cgroup e non ha orizzonte temporale. Il picco recente e' calcolato sui
# campioni reali del controller (memory.current) in una finestra di 15
# minuti, ed e' quindi temporalmente pertinente e verificabile.
# (i percorsi e le costanti sono dichiarati sopra, vicino alla baseline OOM)

sub load_peak_window {
    my $raw = eval { PVE::Tools::file_get_contents($PEAK_FILE) };
    my $res = { status => 'absent', containers => {} };
    return $res if !defined($raw) || $raw eq '';

    my $data = eval { decode_json($raw) };
    if (!ref($data) || ref($data) ne 'HASH'
        || !defined($data->{version}) || $data->{version} + 0 != $PEAK_SCHEMA
        || ref($data->{containers}) ne 'HASH') {
        $res->{status} = 'corrupt';
        return $res;
    }
    $res->{containers} = $data->{containers};
    $res->{status} = 'ok';
    return $res;
}

sub save_peak_window {
    my ($win) = @_;

    mkdir $OOM_DIR if !-d $OOM_DIR;
    return 0 if !-d $OOM_DIR;

    my $json = JSON->new->canonical(1)->encode({
        version => $PEAK_SCHEMA,
        containers => $win->{containers},
    });
    my $tmp = "$PEAK_FILE.tmp.$$";
    my $ok = eval { PVE::Tools::file_set_contents($tmp, $json, 0600); 1 };
    if (!$ok || !rename($tmp, $PEAK_FILE)) {
        unlink $tmp;
        return 0;
    }
    chmod 0600, $PEAK_FILE;
    return 1;
}

# Aggiorna la finestra mobile per un container con un campione di
# memory.current. Restituisce il massimo corrente della finestra.
# Se il campione e' piu' vecchio della finestra, il picco riparte da questo
# valore: nessun dato scaduto viene riutilizzato come picco recente.
sub update_peak_window {
    my ($win, $vmid, $used, $now) = @_;

    $now //= time();
    my $c = $win->{containers}->{$vmid};
    if (!$c || !defined($c->{max}) || ($now - ($c->{ts} // 0)) > $PEAK_WINDOW) {
        $win->{containers}->{$vmid} = { max => $used, ts => $now };
        return $used;
    }
    if ($used >= ($c->{max} // 0)) {
        $c->{max} = $used;
        $c->{ts} = $now;
    }
    return $c->{max};
}

sub peak_window_max {
    my ($win, $vmid, $now) = @_;

    $now //= time();
    my $c = $win->{containers}->{$vmid};
    return 0 if !$c || !defined($c->{max});
    # Un picco piu' vecchio della finestra non e' piu' "recente".
    return 0 if ($now - ($c->{ts} // 0)) > $PEAK_WINDOW;
    return $c->{max};
}

# Picco OSSERVATO persistente: il massimo di memory.current registrato dal
# controller per questo container da quando lo segue. A differenza di
# memory.peak del kernel ha un'origine temporale nota (il controller) e
# quindi e' utilizzabile come riferimento di fabbisogno, purche' resti
# confrontabile con il consumo corrente.
#
# Decadimento: se il consumo resta sotto il picco per molti cicli, il picco
# viene ridotto lentamente (0.99 per campione). Cosi' un transitorio isolato
# non protegge il container per sempre, ma un daemon che continua a toccare
# quel livello lo mantiene.
sub update_observed_peak {
    my ($win, $vmid, $used, $now) = @_;

    $now //= time();
    my $c = $win->{containers}->{$vmid} //= {};
    if (!defined($c->{obs}) || $used > $c->{obs}) {
        $c->{obs} = $used;
        $c->{obs_ts} = $now;
    } elsif ($c->{obs} > 0) {
        # Decadimento: 1% per ciclo fino a $PEAK_DECAY_HITS cicli, poi
        # scarto esplicito del picco. Il solo 1%/ciclo non basta: con un
        # poll di 2 s servono centinaia di cicli (ore) per smaltire un
        # picco, e un picco gonfiato da page cache teneva il container in
        # blocked_floor per tutto quel tempo.
        $c->{decay} = ($c->{decay} // 0) + 1;
        $c->{obs} = int($c->{obs} * 0.99);
        if ($c->{decay} >= $PEAK_DECAY_HITS) {
            # Il consumo e' rimasto sotto il picco per abbastanza tempo:
            # il picco appartiene a una fase passata e non e' piu' un
            # riferimento di fabbisogno valido.
            delete $c->{obs};
            delete $c->{obs_ts};
            delete $c->{decay};
            return 0;
        }
    }
    return $c->{obs};
}

sub observed_peak_max {
    my ($win, $vmid, $now) = @_;

    $now //= time();
    my $c = $win->{containers}->{$vmid};
    return 0 if !$c || !defined($c->{obs});
    # Un picco non piu' toccato da oltre $PEAK_OBS_TTL non descrive il
    # fabbisogno attuale: va ignorato anche se il file non e' stato
    # riscritto (es. servizio fermo, oppure valore ereditato da una
    # versione precedente che registrava memory.current grezzo).
    return 0 if ($now - ($c->{obs_ts} // 0)) > $PEAK_OBS_TTL;
    return $c->{obs};
}

# ---------------------------------------------------------------------------
# Applicazione della nuova RAM tramite i meccanismi nativi PVE
# ---------------------------------------------------------------------------
sub apply_memory {
    my ($vmid, $new_mib) = @_;

    # Il servizio gira in taint mode (eredita da PVE::Daemon) e i VMID
    # arrivano da PVE::Cluster::get_vmlist(): sono quindi marcati come
    # "sporchi". Il VMID finisce nel path del cgroup e deve essere un
    # intero puro, altrimenti PVE::ProcFSTools::write_proc_entry() fallisce
    # con "Insecure dependency in sysopen while running with -T switch".
    my ($clean_vmid) = ("$vmid" =~ m/^(\d+)$/)
        or die "vmid non valido: $vmid\n";
    $vmid = 0 + $clean_vmid;

    die "container $vmid non in esecuzione\n" if !is_running($vmid);

    # Il servizio eredita il taint mode attivo da PVE::Daemon. In questa
    # modalita' Perl considera insicuro qualunque valore proveniente da
    # file o ambiente, e le operazioni successive falliscono con:
    #   - "Insecure dependency in sysopen" (scrittura cgroup)
    #   - "Insecure $ENV{PATH}" (esecuzione di lxc-info da update_pct_config)
    # PVE stesso risolve il secondo caso impostando un PATH esplicito
    # (vedi PVE::Tools::get_host_dpkg_arch); il primo richiede di
    # "ripulire" i valori interi che finiscono nel cgroup.
    local $ENV{PATH} = '/usr/sbin:/usr/bin:/sbin:/bin';

    my $errors;
    PVE::LXC::Config->lock_config($vmid, sub {
        my $conf = PVE::LXC::Config->load_config($vmid);

        my $cur_mem = $conf->{memory} // 0;
        my $cur_swap = $conf->{swap} // 0;

        # Valori destinati al cgroup: interi calcolati qui, non input grezzo.
        # NOTA: $new_mib puo' essere un float (es. 951.75) e arrivare
        # marcato come "sporco". Il vecchio pattern ^(\d+)$ falliva sui
        # float, e ne' int() ne' sprintf rimuovono il taint: il valore
        # arrivava comunque a update_pct_config e il sysopen falliva con
        # "Insecure dependency in sysopen". _num usa una cattura regex,
        # che e' l'unica conversione che de-tainta davvero.
        my $param = { memory => _num($new_mib) };

        if ($cur_swap == 0) {
            $param->{swap} = 0;
        } elsif ($cur_swap > $cur_mem) {
            # PVE esprime lo swap come "memoria + swap": preserva il margine.
            $param->{swap} = _num($new_mib + ($cur_swap - $cur_mem));
        }

        $errors = PVE::LXC::Config->update_pct_config(
            $vmid, $conf, 1, $param, [], [],
        );
        die "hotplug memoria fallito: " . join('; ', values %{ $errors // {} }) . "\n"
            if scalar(keys %{ $errors // {} });

        PVE::LXC::Config->write_config($vmid, $conf);
        $conf = PVE::LXC::Config->load_config($vmid);
        PVE::LXC::update_lxc_config($vmid, $conf);
    });

    return { applied => int($new_mib) };
}

# Verifica dell'esito: confronto tra config persistente e cgroup runtime.
sub verify_memory {
    my ($vmid, $expected_mib) = @_;

    my $conf = PVE::LXC::Config->load_config($vmid);
    my $conf_mib = $conf->{memory} // 0;

    my $stats = read_memory_stats($vmid);
    return { ok => 0, reason => 'cgroup non leggibile' } if !$stats;

    my $cg_mib = $stats->{max} eq 'max'
        ? 0
        : int($stats->{max} / (1024 * 1024) + 0.5);

    my $ok = ($conf_mib == $expected_mib && $cg_mib == $expected_mib) ? 1 : 0;
    return {
        ok => $ok,
        config_mib => $conf_mib,
        cgroup_mib => $cg_mib,
        reason => $ok
            ? 'verificato'
            : "disallineamento (config ${conf_mib} MiB, cgroup ${cg_mib} MiB)",
    };
}

# ---------------------------------------------------------------------------
# Storico append-only delle regolazioni
# ---------------------------------------------------------------------------
my $HISTORY_FILE = '/var/log/pve-rammanager/history.jsonl';
my $HISTORY_MAX_BYTES = 8 * 1024 * 1024;
my $HISTORY_KEEP = 5000;

# ---------------------------------------------------------------------------
# Modifiche in attesa di approvazione (modalita' APPROVAL)
#
# Vivono in /run accanto allo stato runtime: sono proposte del controller,
# non configurazione. Persistono al riavvio dell'API ma non del nodo, il che
# e' corretto: dopo un riavvio le metriche sono diverse e la proposta
# precedente non sarebbe piu' giustificata.
# ---------------------------------------------------------------------------
sub _pending_file { return '/run/pve-rammanager/pending.json'; }

sub read_pending {
    my $f = _pending_file();
    return {} if !-f $f;
    my $raw = eval { PVE::Tools::file_get_contents($f) } // '';
    my $d = eval { decode_json($raw) } // {};
    return ref($d) eq 'HASH' ? $d : {};
}

sub _write_pending {
    my ($d) = @_;
    mkdir '/run/pve-rammanager' if !-d '/run/pve-rammanager';
    # Scrittura atomica: tmp + rename nello stesso filesystem (tmpfs).
    # Evita pending.json corrotto in caso di crash a metà scrittura.
    # Nota: PVE::Tools::file_set_contents ritorna undef in caso di
    # successo e die in caso di errore: usiamo eval + rename.
    my $tmp = _pending_file() . ".tmp.$$";
    my $ok;
    eval {
        PVE::Tools::file_set_contents(
            $tmp, JSON->new->canonical(1)->encode($d),
        );
        $ok = rename($tmp, _pending_file());
    };
    my $err = $@;
    unlink $tmp;
    die "write pending failed: $err" if !$ok;
    return $ok;
}

sub pending_add {
    my ($entry) = @_;
    my $d = read_pending();
    $d->{ $entry->{vmid} } = $entry;
    return _write_pending($d);
}

sub pending_remove {
    my ($vmid, $reason) = @_;
    my $d = read_pending();
    delete $d->{$vmid};
    my $ok = _write_pending($d);

    # Rifiuto esplicito: il controller non deve riproporre la stessa modifica
    # al giro successivo (sarebbe ogni secondo). Registriamo un cooldown.
    if (defined $reason && $reason eq 'reject') {
        my $cf = _reject_file();
        my $r = read_rejects();
        $r->{$vmid} = time();
        mkdir '/run/pve-rammanager' if !-d '/run/pve-rammanager';
        # Stessa garanzia atomica di pending.json
        my $tmp = $cf . ".tmp.$$";
        my $rok;
        eval {
            PVE::Tools::file_set_contents(
                $tmp, JSON->new->canonical(1)->encode($r),
            );
            $rok = rename($tmp, $cf);
        };
        my $err = $@;
        unlink $tmp;
        warn "write rejects failed: $err\n" if !$rok;
    }
    return $ok;
}

sub _reject_file { return '/run/pve-rammanager/rejects.json'; }

sub read_rejects {
    my $f = _reject_file();
    return {} if !-f $f;
    my $raw = eval { PVE::Tools::file_get_contents($f) } // '';
    my $d = eval { decode_json($raw) } // {};
    return ref($d) eq 'HASH' ? $d : {};
}

sub reject_age {
    my ($vmid) = @_;
    my $r = read_rejects();
    my $ts = $r->{$vmid} // 0;
    return 0 if !$ts;
    return time() - $ts;
}

sub pending_clear {
    my ($vmid) = @_;
    return _write_pending({});
}

# ---------------------------------------------------------------------------
# Campionamento RRD (serie temporale per i grafici nativi proxmoxRRDChart)
#
# Registro append-only separato dallo storico delle regolazioni: qui salviamo
# un campione aggregato al minuto, non un evento. Formato identico a quello
# consumato da proxmoxRRDChart: { time: <epoch ms>, ...campo: valore }.
# La finestra temporale e' limitata per non crescere all'infinito.
# ---------------------------------------------------------------------------
my $RRD_FILE = '/var/log/pve-rammanager/rrd.jsonl';
my $RRD_MAX_LINES = 20000;

sub rrd_add {
    my ($sample) = @_;
    my $dir = '/var/log/pve-rammanager';
    mkdir $dir if !-d $dir;
    return 0 if !-d $dir;

    my $line = JSON->new->canonical(1)->encode($sample) . "\n";
    if (-f $RRD_FILE && -s $RRD_FILE > 8 * 1024 * 1024) {
        my @l = eval { split(/\n/, PVE::Tools::file_get_contents($RRD_FILE)) };
        @l = @l[-$RRD_MAX_LINES .. -1] if @l > $RRD_MAX_LINES;
        PVE::Tools::file_set_contents($RRD_FILE, join("\n", @l) . "\n");
    }
    open(my $fh, '>>', $RRD_FILE) or return 0;
    print $fh $line;
    close($fh);
    return 1;
}

# Intervalli accettati, come i timeframe PVE.
my $RRD_TIMEFRAMES = {
    hour => 3600, day => 86400, week => 604800, month => 2592000,
    year => 31536000,
};

sub rrd_read {
    my (%opt) = @_;
    my $tf = $opt{timeframe} // 'hour';
    my $span = $RRD_TIMEFRAMES->{$tf} // 3600;
    my $now = time();
    my $from = $now - $span;

    return [] if !-f $RRD_FILE;
    my $raw = eval { PVE::Tools::file_get_contents($RRD_FILE) } // '';

    my @out;
    foreach my $line (split(/\n/, $raw)) {
        next if $line !~ m/^\s*\{/;
        my $e = eval { decode_json($line) };
        next if !$e;
        my $t = $e->{time} // 0;
        # Campioni in secondi unix. La guardia sul futuro scarta le righe
        # legacy scritte in millisecondi (versione precedente).
        next if $t > $now + 86400;
        push @out, $e if $t >= $from;
    }
    return \@out;
}

sub history_add {
    my ($entry) = @_;

    my $dir = '/var/log/pve-rammanager';
    mkdir $dir if !-d $dir;
    return 0 if !-d $dir;

    $entry->{time} = int(time()) if !defined $entry->{time};
    $entry->{time_iso} //= iso_time($entry->{time});
    my $line = JSON->new->canonical(1)->encode($entry) . "\n";

    if (-f $HISTORY_FILE && -s $HISTORY_FILE > $HISTORY_MAX_BYTES) {
        my @lines = eval { split(/\n/, PVE::Tools::file_get_contents($HISTORY_FILE)) };
        @lines = @lines[-$HISTORY_KEEP .. -1] if @lines > $HISTORY_KEEP;
        PVE::Tools::file_set_contents($HISTORY_FILE, join("\n", @lines) . "\n");
    }

    open(my $fh, '>>', $HISTORY_FILE) or return 0;
    print $fh $line;
    close($fh);
    return 1;
}

sub history_read {
    my (%opt) = @_;
    my $limit = $opt{limit} // 500;
    my $vmid = $opt{vmid};

    return [] if !-f $HISTORY_FILE;
    my $raw = eval { PVE::Tools::file_get_contents($HISTORY_FILE) } // '';
    my @out;
    foreach my $line (reverse split(/\n/, $raw)) {
        next if $line !~ m/^\s*\{/;
        my $e = eval { decode_json($line) };
        next if !$e;
        next if defined($vmid) && $e->{vmid} ne $vmid;
        push @out, $e;
        last if @out >= $limit;
    }
    return \@out;
}

1;
