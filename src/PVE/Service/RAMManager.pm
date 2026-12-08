package PVE::Service::RAMManager;

# Controller nativo del RAM Manager.
#
# Ciclo (intervallo letto da datacenter.cfg -> rammanager.global.poll_interval
# a OGNI giro: le modifiche dalla WebGUI sono operative al ciclo successivo,
# senza riavviare il servizio ne' i container):
#   1. legge la configurazione persistente da pmxcfs;
#   2. considera SOLO i container esplicitamente abilitati;
#   3. legge le metriche reali dal cgroup v2;
#   4. calcola la RAM obiettivo e applica isteresi/stabilita';
#   5. in modalita' MONITOR calcola e registra, senza scrivere nulla;
#   6. in modalita' AUTOMATICA applica con la sequenza canonica PVE,
#      verifica l'esito (config vs cgroup) e scrive lo storico.
#
# Proprieta' in cluster: il controller opera solo sul nodo che ospita
# effettivamente il container (check_running e' locale al nodo).
#
# Concorrenza: un solo processo per nodo (systemd, Type=simple) e il lock
# nativo su datacenter.cfg per ogni scrittura di configurazione.

use strict;
use warnings;

use Time::HiRes qw(sleep time);

use PVE::Cluster;
use PVE::INotify;
use PVE::LXC;
use PVE::LXC::Config;
use PVE::RAMManager;
use PVE::SafeSyslog;

use base qw(PVE::Daemon);

my $cmdline = [$0, @ARGV];

my %daemon_options = (restart_on_error => 5, stop_wait_time => 5);

# Istanziato a livello di package, come i demoni nativi PVE
# (es. PVE::Service::pve_firewall). PVE::Daemon fornisce start/stop/reload,
# pidfile e logging; il demone gira come root.
my $daemon = __PACKAGE__->new('pve-rammanager', $cmdline, %daemon_options);

sub init {
    my ($self) = @_;

    $self->{runtime} = {};
    $self->{last_poll} = {};
}

# Elenco dei container locali (solo questo nodo).
sub local_containers {
    return PVE::RAMManager::local_containers();
}

# Un giro di valutazione. Non solleva mai: un errore su un container non
# deve fermare gli altri ne' il daemon.
sub run_cycle {
    my ($self) = @_;

    # BUGFIX: cfs_read_file() usa la cache di PVE::Cluster, la cui chiave di
    # versione viene aggiornata SOLO da cfs_update(). Senza questa chiamata il
    # demone continuava a leggere la configurazione caricata all'avvio e le
    # modifiche fatte dalla WebGUI non avevano alcun effetto fino al riavvio.
    PVE::Cluster::cfs_update(1);

    my $cfg = eval { PVE::RAMManager::load_config() };
    if (!$cfg) {
        syslog('err', "config non leggibile: $@");
        return;
    }

    my $g = PVE::RAMManager::get_container_params($cfg, -1); # solo globali
    my $host = PVE::RAMManager::host_memory();

    foreach my $vmid (@{ $self->local_containers() }) {
        my $params =
            eval { PVE::RAMManager::get_container_params($cfg, $vmid) };
        if (!$params) {
            syslog('err', "CT $vmid: parametri non validi: $@");
            next;
        }

        next if !PVE::RAMManager::is_managed($params);

        # Un container fermo non ha cgroup: non e' un guasto, e' lo stato
        # normale di un guest spento (es. CT 1069 dopo l'incidente OOM).
        # Marcarlo 'error' produceva un falso "problemi: 1" permanente in
        # dashboard, che mascherava i guasti veri. Si usa uno stato dedicato
        # 'stopped', distinto da 'error' (cgroup atteso ma non leggibile).
        if (!PVE::RAMManager::is_running($vmid)) {
            $self->set_state($vmid, 'stopped', 'container fermo: nessun cgroup');
            next;
        }

        my $stats = eval { PVE::RAMManager::read_memory_stats($vmid) };
        if (!$stats) {
            $self->set_state($vmid, 'error', 'cgroup non accessibile');
            next;
        }

        my $s_rt = $self->{runtime}->{$vmid} //= {};
        my $params_dec = { %$params };
        # Picco recente (D14): finestra mobile di 15 minuti su memory.current,
        # persistita su disco. Un valore piu' vecchio della finestra viene
        # scartato: dopo un riavvio non si eredita un picco non piu' valido.
        my $now = time();
        # Il picco va misurato sulla STESSA metrica usata per used_pct.
        # Con metric=current la page cache viene sottratta: usare
        # memory.current grezzo registrava come "picco" la cache e
        # impediva per sempre la riduzione (CT 1074: obs 240 MiB contro
        # 83 MiB di uso netto).
        my $used_net = PVE::RAMManager::used_bytes($stats, $params->{metric});
        my $win_max = PVE::RAMManager::update_peak_window(
            $self->{peak_win}, $vmid, $used_net, $now,
        );
        # Picco osservato persistente (V21): il massimo dell'uso netto
        # visto dal controller. A differenza di memory.peak del kernel non
        # include fasi precedenti al deploy ne' limiti diversi, quindi e'
        # utilizzabile come riferimento di fabbisogno.
        my $obs_peak = PVE::RAMManager::update_observed_peak(
            $self->{peak_win}, $vmid, $used_net, $now,
        );
        $self->{peak_dirty} = 1;
        $params_dec->{recent_peak} = $win_max;
        $params_dec->{observed_peak} = $obs_peak;
        $params_dec->{recent_peak_valid} = $win_max > 0 ? 1 : 0;
        # Baseline OOM persistente (D01): il confronto non avviene piu' con
        # un valore in memoria che si azzera al riavvio, ma con la baseline
        # su disco che sopravvive al riavvio del servizio. Un OOM avvenuto
        # mentre il servizio era fermo viene cosi' rilevato al primo ciclo.
        my $oom = PVE::RAMManager::evaluate_oom_state(
            $stats, $self->{oom_baseline}, $vmid,
        );
        if ($oom->{new_entry}) {
            $self->{oom_baseline}->{containers}->{$vmid} = $oom->{new_entry};
            $self->{oom_dirty} = 1;
        }
        $params_dec->{oom_state} = $oom->{state};
        $params_dec->{oom_delta} = $oom->{delta_oom};
        # Un OOM nuovo o non verificabile sospende le riduzioni; uno storico
        # no (la baseline lo assorbe). 'rigenerato' non e' un nuovo evento.
        my $oom_block = ($oom->{state} eq 'nuovo'
                          || $oom->{state} eq 'non_verificabile') ? 1 : 0;
        $params_dec->{oom_block} = $oom_block;
        $params_dec->{oom_baseline} = $oom->{new_entry}
            ? $oom->{new_entry}->{oom_kill} : undef;
        $params_dec->{oom_reason} = $oom->{reason};
        $params_dec->{pressure_baseline} =
            $oom->{new_entry} ? $oom->{new_entry}->{pressure_max} : undef;
        my $decision = PVE::RAMManager::decide(
            $stats, $params_dec, $host->{available}, $params->{metric},
        );
        # Lo stato OOM fa parte della decisione esposta all'API/WebGUI.
        $decision->{oom_state} = $oom->{state};
        $decision->{oom_reason} = $oom->{reason};
        $decision->{oom_delta} = $oom->{delta_oom};

        $self->record_sample($vmid, $decision);

        if ($decision->{action} eq 'none' || $decision->{action} eq 'skip') {
            # Lo stato e' quello esplicito prodotto da decide() (D06): un
            # blocco da OOM o da floor NON e' 'regular'. 'action=none' non
            # significa "tutto bene", significa "nessuna variazione", che
            # puo' dipendere da una protezione attiva.
            my $st = $decision->{state};
            $st = 'waiting' if !defined($st) || $st eq '';
            $self->set_state($vmid, $st, $decision->{reason}, $decision);
            next;
        }

        # Isteresi: servono N campioni consecutivi fuori banda nella
        # stessa direzione. Un picco isolato non genera modifiche.
        my $key = $decision->{action};
        my $s = $self->{runtime}->{$vmid} //= {};
        if (($s->{streak_dir} // '') ne $key) {
            $s->{streak_dir} = $key;
            $s->{streak} = 0;
        }
        $s->{streak}++;

        my $need = $params->{stability_samples};
        if ($s->{streak} < $need) {
            $self->set_state($vmid, 'evaluating',
                "fuori banda da $s->{streak}/$need campioni", $decision);
            next;
        }

        my $last = $s->{last_change} // 0;
        if (time() - $last < $params->{min_interval}) {
            $self->set_state($vmid, 'waiting',
                'intervallo minimo tra modifiche', $decision);
            next;
        }

        if ($params->{mode} eq 'monitor') {
            $self->set_state($vmid, 'dry-run',
                'monitor: ' . $decision->{action} . ' a '
                    . $decision->{new_mib} . ' MiB', $decision);

            # BUGFIX: con poll_interval=1 questo blocco scriveva una riga di
            # storico AL SECONDO (3600/ora) in modalita' monitor, rendendo lo
            # storico illeggibile. Registriamo solo quando la decisione cambia
            # oppure, se resta identica, al massimo una volta ogni min_interval.
            my $sig = join(':', $decision->{action}, $decision->{new_mib},
                $params->{target_pct});
            my $last_rec = $s->{last_sim} // {};
            my $changed = ($last_rec->{sig} // '') ne $sig;
            my $expired = (time() - ($last_rec->{ts} // 0))
                >= ($params->{min_interval} // 60);

            if ($changed || $expired) {
                PVE::RAMManager::history_add({
                    actor => 'controller',
                    vmid => $vmid,
                    mode => 'monitor',
                    action => $decision->{action},
                    old_mib => int($decision->{current} / (1024 * 1024) + 0.5),
                    new_mib => $decision->{new_mib},
                    used_mib => int($decision->{used} / (1024 * 1024) + 0.5),
                    used_pct => sprintf('%.2f', $decision->{used_pct}),
                    target_pct => $params->{target_pct},
                    reason => $decision->{reason},
                    result => 'simulated',
                });
                $s->{last_sim} = { sig => $sig, ts => time() };
            }
            next;
        }

        my $old_mib = int($decision->{current} / (1024 * 1024) + 0.5);
        my $new_mib = $decision->{new_mib};
        my $row_name = eval { PVE::LXC::Config->load_config($vmid)->{hostname} } // '';

        # Modalita' APPROVAZIONE MANUALE: la modifica viene solo proposta.
        # Resta in attesa che l'amministratore la confermi dalla WebGUI;
        # il controller non scrive nulla di propria iniziativa.
        if ($params->{mode} eq 'approval') {
            # Se la proposta e' stata rifiutata di recente, il controller non
            # deve riproporla subito (altrimenti la decisione dell'operatore
            # viene annullata nel giro successivo, ogni secondo).
            # Il cooldown dura min_interval (minimo 60s).
            my $cool = $params->{min_interval} || 60;
            $cool = 60 if $cool < 60;
            my $age = PVE::RAMManager::reject_age($vmid);
            if ($age && $age < $cool) {
                $self->set_state($vmid, 'waiting',
                    'proposta rifiutata: attendo ' . ($cool - $age) . 's',
                    $decision);
                next;
            }

            my $pending = PVE::RAMManager::read_pending();
            if (!$pending->{$vmid}) {
                PVE::RAMManager::pending_add({
                    vmid => $vmid,
                    name => $row_name,
                    action => $decision->{action},
                    old_mib => $old_mib,
                    new_mib => $new_mib,
                    used_mib => int($decision->{used} / (1024 * 1024) + 0.5),
                    used_pct => sprintf('%.2f', $decision->{used_pct}),
                    target_pct => $params->{target_pct},
                    priority => $params->{priority},
                    group => $params->{group},
                    reason => $decision->{reason},
                    proposed_at => time(),
                    actor => 'controller',
                });
                PVE::RAMManager::history_add({
                    actor => 'controller',
                    vmid => $vmid,
                    mode => 'approval',
                    action => $decision->{action},
                    old_mib => $old_mib,
                    new_mib => $new_mib,
                    used_mib => int($decision->{used} / (1024 * 1024) + 0.5),
                    used_pct => sprintf('%.2f', $decision->{used_pct}),
                    target_pct => $params->{target_pct},
                    reason => $decision->{reason},
                    result => 'proposed',
                });
            }
            $self->set_state($vmid, 'pending',
                "in attesa di approvazione: $decision->{action} a $new_mib MiB",
                $decision);
            next;
        }

        my $ok = eval {
            PVE::RAMManager::apply_memory($vmid, $new_mib);
            1;
        };

        if (!$ok) {
            my $err = $@ || 'errore sconosciuto';
            chomp $err;
            $self->set_state($vmid, 'error', "applicazione fallita: $err",
                $decision);
            PVE::RAMManager::history_add({
                actor => 'controller',
                vmid => $vmid,
                mode => 'automatic',
                action => $decision->{action},
                old_mib => $old_mib,
                new_mib => $new_mib,
                used_mib => int($decision->{used} / (1024 * 1024) + 0.5),
                used_pct => sprintf('%.2f', $decision->{used_pct}),
                target_pct => $params->{target_pct},
                reason => $decision->{reason},
                result => 'error',
                error => $err,
            });
            # In caso di errore il valore sicuro precedente resta in vigore.
            next;
        }

        my $verify = PVE::RAMManager::verify_memory($vmid, $new_mib);
        $s->{last_change} = time();
        $s->{streak} = 0;
        $s->{streak_dir} = undef;

        $self->set_state(
            $vmid,
            $verify->{ok} ? 'regular' : 'mismatch',
            sprintf('%s da %d a %d MiB (%s)',
                $decision->{action} eq 'increase' ? 'aumentata' : 'ridotta',
                $old_mib, $new_mib, $verify->{reason}),
            $decision,
        );

        PVE::RAMManager::history_add({
            actor => 'controller',
            vmid => $vmid,
            mode => 'automatic',
            action => $decision->{action},
            old_mib => $old_mib,
            new_mib => $new_mib,
            used_mib => int($decision->{used} / (1024 * 1024) + 0.5),
            used_pct => sprintf('%.2f', $decision->{used_pct}),
            target_pct => $params->{target_pct},
            reason => $decision->{reason},
            result => $verify->{ok} ? 'applied' : 'mismatch',
            config_mib => $verify->{config_mib},
            cgroup_mib => $verify->{cgroup_mib},
            error => $verify->{ok} ? undef : $verify->{reason},
        });

        syslog('info', sprintf(
            "CT %d: RAM %s %d -> %d MiB (target %s%%, uso %.1f%%)",
            $vmid,
            $decision->{action} eq 'increase' ? 'aumentata' : 'ridotta',
            $old_mib, $new_mib, $params->{target_pct}, $decision->{used_pct},
        ));
    }
}

sub record_sample {
    my ($self, $vmid, $decision) = @_;
    my $s = $self->{runtime}->{$vmid} //= {};
    $s->{last_used_pct} = $decision->{used_pct};
    # Riallinea la baseline OOM quando il controller segnala un evento nuovo:
    # cosi' la successiva riduzione non resta bloccata all'infinito, ma
    # ripartira' solo dopo che il fabbisogno e' stato riosservato.
    if (($decision->{oom_new} // 0) && defined($decision->{oom_kill})) {
        $s->{oom_baseline} = $decision->{oom_kill};
        $s->{oom_blocked_ts} = time();
    }
    # Riallinea anche la pressione: il blocco dura un ciclo, poi il nuovo
    # valore diventa la base e le riduzioni possono riprendere solo se il
    # fabbisogno viene riosservato.
    if (($decision->{pressure_new} // 0) && defined($decision->{pressure_max})) {
        $s->{pressure_baseline} = $decision->{pressure_max};
        $s->{pressure_blocked_ts} = time();
    }
    # Massimo consumo REALE osservato nella finestra recente: protegge da
    # daemon che assorbono memoria a ondate tra un campione e l'altro.
    # Si usa memory.current (usato), mai il valore di decisione (used_req),
    # che e' derivato e non rappresenta una misura del cgroup.
    my $now = time();
    my $used = $decision->{used} // 0;
    my $w = $s->{peak_win};
    if (!$w || $now - ($w->{ts} // 0) > 900 || $used >= ($w->{max} // 0)) {
        $s->{peak_win} = { max => $used, ts => $now };
    }
    # Picco persistente: il massimo assoluto visto dall'avvio del servizio.
    # Non scade: serve a non dimenticare che il daemon ha gia' richiesto
    # molta memoria (es. vextad del CT 1097). Un daemon riconfigurato o
    # riavviato cambia comportamento, quindi il valore viene abbassato
    # lentamente (decadimento 1%/campione) invece di essere azzerato.
    if (!defined $s->{peak_abs}) {
        # Al primo campione dopo un restart si parte dall'uso corrente.
        # memory.peak NON e' utilizzabile come baseline: e' cumulativo dal
        # boot del cgroup e include fasi non rappresentative (sync iniziale,
        # import blocchi, vecchi limiti piu' alti). Su questa flotta supera
        # spesso il limite attuale di 2-15 volte, quindi usarlo come floor
        # bloccherebbe ogni riduzione. Il vero picco di regime viene appreso
        # campione per campione e non scade (solo decadimento lento).
        $s->{peak_abs} = $used;
    } elsif ($used > $s->{peak_abs}) {
        $s->{peak_abs} = $used;
    } elsif ($s->{peak_abs} > 0) {
        $s->{peak_abs} = int($s->{peak_abs} * 0.99);
    }
    return $s->{peak_win}->{max};
}

sub set_state {
    my ($self, $vmid, $state, $reason, $decision) = @_;

    my $s = $self->{runtime}->{$vmid} //= {};
    $s->{state} = $state;
    $s->{reason} = $reason;
    $s->{ts} = time();
    $s->{decision} = $decision if $decision;
    PVE::RAMManager::publish_state($vmid, $s);
}

sub run {
    my ($self) = @_;

    $self->{runtime} = {};
    PVE::RAMManager::reset_runtime();

    # Baseline OOM persistente (D01): caricata dal disco PRIMA del primo
    # ciclo. Se il file e' assente/corrotto/incompatibile non viene
    # sovrascritto silenziosamente: lo stato e' dichiarato e le nuove
    # entry vengono ricostruite, mantenendo traccia dell'anomalia.
    $self->{oom_baseline} = PVE::RAMManager::load_oom_baseline();
    $self->{oom_dirty} = 0;
    # Firma del file (dev:inode:mtime): serve a riconoscere le modifiche
    # esterne, cioe' l'azzeramento fatto dalla WebGUI (POST /oom/reset).
    my @oom_st = stat(PVE::RAMManager::_oom_file());
    $self->{oom_sig} = @oom_st ? "$oom_st[0]:$oom_st[1]:$oom_st[9]" : 'missing';
    if ($self->{oom_baseline}->{status} ne 'ok') {
        syslog('warning',
            'baseline OOM %s: %s', $self->{oom_baseline}->{status},
            $self->{oom_baseline}->{error} // 'ricostruzione');
    }

    # Picco recente persistito (D14): la finestra di 15 minuti sopravvive
    # al riavvio, cosi' il controller non riparte da zero campioni.
    $self->{peak_win} = PVE::RAMManager::load_peak_window();
    $self->{peak_dirty} = 0;

    syslog('info', 'RAM Manager avviato');
    my $last_log = 0;
    my $last_rrd = 0;

    # Uscita ordinata sullo stop.
    #
    # PVE::Daemon non ha worker per questo demone (max_workers non e'
    # impostato), quindi start() invoca direttamente run() e l'uscita dal
    # ciclo dipende SOLO da questo flag: il gestore di SIGTERM di Daemon.pm
    # (riga 334) imposta $self->{terminate} = 1 ma non interrompe run().
    # Con un `while (1)` il processo restava vivo fino al SIGKILL inviato da
    # Daemon.pm::stop() dopo stop_wait_time secondi: systemd registrava
    # "code=killed, status=9/KILL" a ogni stop.
    #
    # Ogni iterazione completa il ciclo (lettura, decisione, flush della
    # baseline OOM e della finestra dei picchi) prima di ricontrollare il
    # flag: non si esce a meta' di un aggiornamento di stato.
    while (!$self->{terminate}) {
        my $interval = eval {
            my $cfg = PVE::RAMManager::load_config();
            my $g = PVE::RAMManager::get_container_params($cfg, -1);
            $g->{poll_interval};
        } // 1;

        eval { $self->run_cycle() };

        # Rilevamento di modifiche esterne alla baseline OOM.
        #
        # L'endpoint POST /oom/reset (pulsante "Azzera OOM" della WebGUI)
        # riscrive il file su disco, ma il demone tiene la baseline in
        # memoria e la risalverebbe al primo ciclo utile: l'azzeramento
        # veniva annullato dopo pochi secondi. Qui si confronta mtime e
        # inode del file con quelli dell'ultima lettura/scrittura: se il
        # file e' cambiato per mano altrui, la copia in memoria viene
        # scartata e ricaricata PRIMA del flush, cosi' i dati azzerati
        # non vengono sovrascritti.
        my @fstat = stat(PVE::RAMManager::_oom_file());
        my $cur_sig = @fstat ? "$fstat[0]:$fstat[1]:$fstat[9]" : 'missing';
        if (defined($self->{oom_sig}) && $self->{oom_sig} ne $cur_sig) {
            # Il file e' cambiato dall'esterno: la memoria non e' piu'
            # autorevole. Si scarta il dirty pendente e si rilegge.
            $self->{oom_baseline} = PVE::RAMManager::load_oom_baseline();
            $self->{oom_dirty} = 0;
            $self->{oom_gen} = ($self->{oom_gen} // 0) + 1;
            syslog('info', 'baseline OOM ricaricata (modifica esterna)');
        }
        $self->{oom_sig} = $cur_sig;

        # Flush della baseline OOM: solo quando un valore e' cambiato, per
        # non generare I/O a ogni ciclo. La scrittura e' atomica, quindi un
        # crash qui non corrompe il file precedente (D01).
        if ($self->{oom_dirty}) {
            my $ok = eval { PVE::RAMManager::save_oom_baseline($self->{oom_baseline}) };
            if ($ok) {
                $self->{oom_dirty} = 0;
                # Firma aggiornata dopo la scrittura, altrimenti il ciclo
                # successivo vedrebbe il proprio file come "esterno".
                my @s2 = stat(PVE::RAMManager::_oom_file());
                $self->{oom_sig} = @s2 ? "$s2[0]:$s2[1]:$s2[9]" : 'missing';
            } else {
                syslog('err', 'salvataggio baseline OOM fallito: %s', $@ // 'errore I/O');
            }
        }
        if ($self->{peak_dirty}) {
            my $ok = eval { PVE::RAMManager::save_peak_window($self->{peak_win}) };
            $self->{peak_dirty} = 0 if $ok;
        }

        # Campione per i grafici nativi (proxmoxRRDChart) ogni 30 secondi:
        # aggregato, non un evento. Formato compatibile con quello PVE.
        if (time() - $last_rrd >= 30) {
            eval { $self->record_rrd() };
            $last_rrd = time();
        }
        syslog('err', "ciclo fallito: $@") if $@;

        if (time() - $last_log > 300) {
            $self->log_status();
            $last_log = time();
        }

        # Attesa frazionata: con un singolo sleep($interval) un intervallo
        # di polling lungo (configurabile da datacenter.cfg) ritarderebbe
        # l'uscita oltre stop_wait_time (5 s), riportando il SIGKILL che
        # questo ciclo evita. Qui il flag viene ricontrollato ogni secondo.
        my $wait = $interval > 0 ? $interval : 1;
        while ($wait > 0 && !$self->{terminate}) {
            my $step = $wait > 1 ? 1 : $wait;
            sleep($step);
            $wait -= $step;
        }
    }

    # Flush finale: un eventuale stato marcato come modificato nell'ultimo
    # ciclo viene scritto prima di uscire, cosi' uno stop non perde la
    # baseline OOM ne' la finestra dei picchi. Le scritture sono atomiche e
    # gli errori non impediscono l'uscita.
    if ($self->{oom_dirty}) {
        eval { PVE::RAMManager::save_oom_baseline($self->{oom_baseline}) };
        syslog('err', 'flush finale baseline OOM fallito: %s', $@) if $@;
    }
    if ($self->{peak_dirty}) {
        eval { PVE::RAMManager::save_peak_window($self->{peak_win}) };
        syslog('err', 'flush finale finestra picchi fallito: %s', $@) if $@;
    }

    syslog('info', 'RAM Manager arrestato su richiesta');
}

# Campiona lo stato aggregato del nodo per i grafici storici.
# Formato identico a quello consumato da proxmoxRRDChart.
sub record_rrd {
    my ($self) = @_;

    # guest_list()/local_containers() leggono la cache di PVE::Cluster:
    # senza il refresh restituiscono una lista vuota (campioni a zero).
    PVE::Cluster::cfs_update(1);

    my $host = PVE::RAMManager::host_memory();
    my $host_total = $host->{total} // 0;
    my $host_avail = $host->{available} // 0;

    my $cfg = eval { PVE::RAMManager::load_config() } // { global => {} };
    # local_containers() restituisce un ARRAYREF, non una lista.
    my $local = PVE::RAMManager::local_containers() // [];
    my ($used, $assigned, $target, $managed) = (0, 0, 0, 0);

    foreach my $vmid (@$local) {
        next if !PVE::RAMManager::is_running($vmid);
        my $stats = eval { PVE::RAMManager::read_memory_stats($vmid) };
        next if !$stats;

        my $cur = ($stats->{max} // 'max') eq 'max' ? 0 : $stats->{max} + 0;
        my $u = PVE::RAMManager::used_bytes($stats, 'current') // 0;
        $used += $u;
        $assigned += $cur;

        my $p = PVE::RAMManager::get_container_params($cfg, $vmid);
        if (PVE::RAMManager::is_managed($p)) {
            $managed++;
            $target += PVE::RAMManager::calculate_target(
                $u, $p->{target_pct}) // 0;
        }
    }

    PVE::RAMManager::rrd_add({
        # Secondi unix, come l'API rrddata nativa di PVE: i modelli
        # pve-rrd-*/rammanager-rrd usano dateFormat 'timestamp' (secondi).
        time => time(),
        memtotal => $host_total + 0,
        memused => ($host_total - $host_avail) + 0,
        memavailable => $host_avail + 0,
        ctused => $used + 0,
        ctassigned => $assigned + 0,
        cttarget => $target + 0,
        ctmanaged => $managed + 0,
        ctused_pct => $assigned
            ? sprintf('%.2f', $used * 100 / $assigned) + 0 : 0,
    });

    return 1;
}

sub log_status {
    my ($self) = @_;

    my $cfg = eval { PVE::RAMManager::load_config() } // { global => {} };
    my $managed = 0;
    foreach my $vmid (keys %{ $cfg->{containers} // {} }) {
        $managed++ if $cfg->{containers}->{$vmid}->{enabled};
    }
    my $host = PVE::RAMManager::host_memory();
    syslog('info', sprintf(
        'stato: %d container gestiti, host liberi %.1f GB su %.1f GB',
        $managed,
        ($host->{available} // 0) / 1073741824,
        ($host->{total} // 0) / 1073741824,
    ));
}

# I metodi start/restart/stop/status non sono definiti a mano: vengono
# generati da PVE::Daemon tramite register_*_command (che li registra come
# metodi della classe). Servono ENTRAMBI:
#   - le register_*_command, che creano i metodi invocabili;
#   - $cmddef, che PVE::CLIHandler::run_cli_handler legge per la dispatch.
$daemon->register_start_command("Avvia il controller del RAM Manager.");
$daemon->register_restart_command(0, "Riavvia il controller del RAM Manager.");
$daemon->register_stop_command("Arresta il controller del RAM Manager.");
$daemon->register_status_command("Mostra lo stato del controller del RAM Manager.");

our $cmddef = {
    start => [__PACKAGE__, 'start', []],
    restart => [__PACKAGE__, 'restart', []],
    stop => [__PACKAGE__, 'stop', []],
    status => [
        __PACKAGE__,
        'status',
        [],
        undef,
        sub { print shift . "\n"; },
    ],
};

1;
