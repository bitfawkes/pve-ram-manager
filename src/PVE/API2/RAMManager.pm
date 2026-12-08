package PVE::API2::RAMManager;

# API native per il RAM Manager (/api2/json/rammanager).
#
# Autorizzazioni (ACL originali):
#   Sys.Audit   - lettura configurazione, stato e storico
#   Sys.Modify  - modifica configurazione, abilitazione, applicazione manuale
#
# La WebGUI originale consuma questi endpoint senza alcun proxy.

use strict;
use warnings;

use JSON;

use PVE::Exception qw(raise_param_exc);
use PVE::INotify;
use PVE::JSONSchema qw(get_standard_option);
use PVE::API2::LXC;
use PVE::LXC;
use PVE::LXC::Config;
use PVE::RAMManager;
use PVE::RESTHandler;
use PVE::RPCEnvironment;
use PVE::SafeSyslog;
use PVE::Tools;

use base qw(PVE::RESTHandler);

my $vmid_schema = {
    type => 'integer',
    minimum => 100,
    description => "LXC container ID.",
};

my $param_props = {
    mode => {
        type => 'string',
        enum => ['disabled', 'monitor', 'approval', 'automatic'],
        optional => 1,
        description => "Operating mode (disabled, monitor, approval, automatic).",
    },
    profile => {
        type => 'string',
        enum => ['conservative', 'balanced', 'aggressive', 'critical_safe',
                 'memory_dense', 'steady_state', 'burst_tolerant',
                 'reclaim_first', 'night_mode'],
        optional => 1,
        description => "Orchestration profile: sets verifiable tuning values.",
    },
    priority => {
        type => 'string',
        enum => ['critical', 'high', 'normal', 'low'],
        optional => 1,
        description => "Allocation priority used when memory is scarce.",
    },
    group => {
        type => 'string',
        maxLength => 64,
        pattern => '[A-Za-z0-9_.-]+',
        optional => 1,
        description => "Logical group this container belongs to.",
    },
    weight => {
        type => 'integer',
        minimum => 1,
        maximum => 100,
        optional => 1,
        description => "Allocation weight (1-100), used as tie-breaker.",
    },
    target_pct => {
        type => 'number',
        minimum => 5,
        maximum => 99,
        optional => 1,
        description => "Target memory usage in percent of the assigned memory.",
    },
    tolerance_pct => {
        type => 'number',
        minimum => 0,
        maximum => 20,
        optional => 1,
        description => "Tolerance band around the target, in percent points.",
    },
    poll_interval => {
        type => 'integer',
        minimum => 1,
        maximum => 60,
        optional => 1,
        description => "Monitoring interval in seconds.",
    },
    min_interval => {
        type => 'integer',
        minimum => 0,
        maximum => 86400,
        optional => 1,
        description => "Minimum seconds between two adjustments.",
    },
    stability_samples => {
        type => 'integer',
        minimum => 3,
        maximum => 600,
        optional => 1,
        description => "Consecutive out-of-band samples required before acting.",
    },
    max_increase_pct => {
        type => 'number',
        minimum => 1,
        maximum => 100,
        optional => 1,
        description => "Maximum increase per adjustment, in percent of current limit.",
    },
    max_decrease_pct => {
        type => 'number',
        minimum => 1,
        maximum => 100,
        optional => 1,
        description => "Maximum decrease per adjustment, in percent of current limit.",
    },
    min_memory => {
        type => 'integer',
        minimum => 0,
        maximum => 1048576,
        optional => 1,
        description => "Minimum memory in MiB (0 means no policy floor).",
    },
    max_memory => {
        type => 'integer',
        minimum => 0,
        maximum => 4194304,
        optional => 1,
        description => "Maximum memory in MiB (0 means unlimited).",
    },
    host_reserve => {
        type => 'integer',
        minimum => 0,
        maximum => 262144,
        optional => 1,
        description => "Host memory to keep free, in MiB.",
    },
    metric => {
        type => 'string',
        enum => ['current', 'anon'],
        optional => 1,
        description => "cgroup v2 metric used for the calculation. " .
            "'current' = memory.current minus page cache (PVE status " .
            "'mem' convention), 'anon' = anonymous memory only.",
    },
};

# Campi che un override individuale puo' ridefinire.
my $override_keys = [qw(mode profile priority group weight target_pct tolerance_pct
    min_interval max_increase_pct max_decrease_pct min_memory max_memory
    host_reserve stability_samples metric)];

# Espande il parametro 'profile' nei valori concreti che rappresenta.
# Senza questa espansione 'profile' sarebbe solo un'etichetta senza effetto.
my $expand_profile = sub {
    my ($patch) = @_;
    return $patch if !$patch->{profile};
    my $exp = PVE::RAMManager::expand_profile($patch->{profile}, $patch);
    return $exp if %$exp;
    return $patch;
};

my $select_params = sub {
    my ($param, $with_enabled) = @_;

    my $out = {};
    foreach my $k (@$override_keys) {
        $out->{$k} = $param->{$k} if exists $param->{$k};
    }
    if ($with_enabled && exists $param->{enabled}) {
        $out->{enabled} = $param->{enabled} ? 1 : 0;
    }
    if (exists $param->{delete}) {
        # split_list e' context-sensitive: dentro [] verrebbe chiamato in
        # contesto scalare e restituirebbe il NUMERO di elementi, creando
        # un array con un solo valore numerico. Va valutato in lista.
        my @del = PVE::Tools::split_list($param->{delete} // '');
        $out->{_delete} = \@del;
    }
    return $out;
};

# ---------------------------------------------------------------------------
# Configurazione
# ---------------------------------------------------------------------------
__PACKAGE__->register_method({
    name => 'get_config',
    path => 'config',
    method => 'GET',
    description => "Get the global RAM Manager configuration and defaults.",
    permissions => {
        check => ['perm', '/', ['Sys.Audit']],
    },
    parameters => {
        additionalProperties => 0,
        properties => {},
    },
    returns => { type => 'object' },
    code => sub {
        my $cfg = PVE::RAMManager::load_config();
        my $global = PVE::RAMManager::normalize_params($cfg->{global});
        return {
            global => $global,
            containers => $cfg->{containers},
            host => PVE::RAMManager::host_memory(),
            nodename => PVE::INotify::nodename(),
            defaults => {
                mode => 'disabled',
                target_pct => 90,
                tolerance_pct => 3,
                poll_interval => 1,
                min_interval => 60,
                stability_samples => 3,
                max_increase_pct => 10,
                max_decrease_pct => 10,
                min_memory => 512,
                max_memory => 0,
                host_reserve => 4096,
                metric => 'current',
            },
            limits => {
                target_pct => [5, 99],
                tolerance_pct => [0, 20],
                poll_interval => [1, 60],
                min_interval => [0, 86400],
                stability_samples => [3, 600],
                max_increase_pct => [1, 100],
                max_decrease_pct => [1, 100],
                min_memory => [0, 1048576],
                max_memory => [0, 4194304],
                host_reserve => [0, 262144],
                metrics => ['current', 'anon'],
            },
        };
    },
});

__PACKAGE__->register_method({
    name => 'set_config',
    path => 'config',
    method => 'PUT',
    description => "Update the global RAM Manager configuration.",
    protected => 1,
    permissions => {
        check => ['perm', '/', ['Sys.Modify']],
    },
    parameters => {
        additionalProperties => 0,
        properties => {
            delete => {
                type => 'string',
                optional => 1,
                description => "Comma separated list of parameters to reset.",
            },
            %$param_props,
        },
    },
    returns => { type => 'object' },
    code => sub {
        my ($param) = @_;

        my $patch = $expand_profile->($select_params->($param, 0));
        my $del = delete $patch->{_delete} // [];

        my $global = PVE::RAMManager::update_config(sub {
            my ($cfg) = @_;

            foreach my $k (@$del) {
                delete $cfg->{global}->{$k} if exists $cfg->{global}->{$k};
            }
            foreach my $k (keys %$patch) {
                $cfg->{global}->{$k} = $patch->{$k};
            }
            return PVE::RAMManager::normalize_params($cfg->{global});
        });

        return { global => $global };
    },
});

# ---------------------------------------------------------------------------
# Container
# ---------------------------------------------------------------------------
__PACKAGE__->register_method({
    name => 'list_containers',
    path => 'containers',
    method => 'GET',
    description => "List LXC containers with RAM statistics and effective parameters.",
    permissions => {
        check => ['perm', '/', ['Sys.Audit']],
    },
    parameters => {
        additionalProperties => 0,
        properties => {
            vmid => { %$vmid_schema, optional => 1 },
        },
    },
    returns => { type => 'array', items => { type => 'object' } },
    code => sub {
        my ($param) = @_;

        my $cfg = PVE::RAMManager::load_config();
        my $host = PVE::RAMManager::host_memory();
        my $state = PVE::RAMManager::read_state();

        # Elenco dei container da pmxcfs (verificato: get_vmlist richiede un
        # cfs_update se la cache non e' popolata nel processo corrente).
        my $ids = PVE::RAMManager::guest_list();

        my $res = [];
        # Baseline OOM caricata UNA volta: serve per i delta per-container
        # e rileggerla a ogni iterazione su 190 container sarebbe 190 letture
        # dello stesso file JSON.
        my $oom_baseline = PVE::RAMManager::load_oom_baseline();
        foreach my $vmid (sort { $a <=> $b } keys %$ids) {
            my $ct = $ids->{$vmid};
            next if ($ct->{type} // '') ne 'lxc';
            next if defined($param->{vmid}) && $param->{vmid} != $vmid;

            my $status = 'stopped';
            if (PVE::RAMManager::is_running($vmid)) {
                $status = 'running';
            }

            my ($params, $source) = PVE::RAMManager::get_container_params($cfg, $vmid);

            # Nome dalla config LXC: get_vmlist non lo espone.
            my $lxc_conf = eval { PVE::LXC::Config->load_config($vmid) } // {};
            my $name = $lxc_conf->{hostname};

            # Campi appiattiti, cosi' la WebGUI puo' legarli direttamente
            # alle colonne della griglia.
            my $entry = {
                vmid => $vmid + 0,
                name => $name,
                status => $status,
                node => $ct->{node},
                enabled => $params->{enabled} ? 1 : 0,
                mode => $params->{mode},
                target_pct => $params->{target_pct} + 0,
                tolerance_pct => $params->{tolerance_pct} + 0,
                min_interval => $params->{min_interval} + 0,
                min_memory => $params->{min_memory} + 0,
                max_memory => $params->{max_memory} + 0,
                max_increase_pct => $params->{max_increase_pct} + 0,
                max_decrease_pct => $params->{max_decrease_pct} + 0,
                stability_samples => $params->{stability_samples} + 0,
                metric => $params->{metric},
                params => $params,
                source => $source,
                # Override individuale effettivo (per la finestra di modifica):
                # nullo quando il container eredita i valori globali.
                override => $cfg->{containers}->{$vmid} // {},
                managed => PVE::RAMManager::is_managed($params) ? 1 : 0,
                controller => $state->{$vmid} // {},
            };

            if ($status eq 'running') {
                my $stats = eval { PVE::RAMManager::read_memory_stats($vmid) };
                if ($stats) {
                    my $used = PVE::RAMManager::used_bytes($stats, $params->{metric});
                    my $cur_bytes = $stats->{max} eq 'max' ? 0 : $stats->{max};
                    $entry->{max_mib} = $cur_bytes ? int($cur_bytes / 1048576) : 0;
                    $entry->{used} = $used + 0;
                    # Arrotondamento uniforme con /plan (D13).
                    $entry->{used_mib} = int($used / 1048576 + 0.5);
                    $entry->{used_pct} = $cur_bytes
                        ? sprintf('%.2f', $used * 100 / $cur_bytes) + 0
                        : 0;
                    $entry->{target_mib} = int(
                        (PVE::RAMManager::calculate_target($used, $params->{target_pct}) // 0)
                            / 1048576
                    );
                    $entry->{memfile_mib} = int(($stats->{file} // 0) / 1048576);
                    # D10: la percentuale NON e' memory.current/limite ma
                    # (current - page cache)/limite. Chi legge deve poterlo
                    # sapere: la metrica e' dichiarata nel payload e i valori
                    # grezzi sono esposti per il confronto.
                    $entry->{metric} = $params->{metric};
                    $entry->{metric_label} = $params->{metric} eq 'anon'
                        ? 'anonima' : 'current meno page cache';
                    $entry->{memcurrent_mib} = int(($stats->{used} // 0) / 1048576 + 0.5);
                    $entry->{anon_mib} = int(($stats->{anon} // 0) / 1048576 + 0.5);
                    $entry->{cache_mib} = int(($stats->{file} // 0) / 1048576 + 0.5);

                    # Contatore OOM. Due valori distinti, perche' misurano
                    # cose diverse:
                    #   oom_kill = processi effettivamente terminati
                    #   oom      = eventi OOM complessivi del cgroup
                    # Sono CUMULATIVI dall'avvio del cgroup, quindi servono
                    # i delta rispetto alla baseline per sapere quanti ne
                    # sono avvenuti "di recente". delta_oom e' il dato che
                    # interessa all'operatore: se cresce, il container ha
                    # subito un OOM dall'ultima verifica.
                    my $ev = $stats->{events} // {};
                    $entry->{oom} = defined($ev->{oom}) ? $ev->{oom} + 0 : undef;
                    $entry->{oom_kill} = defined($ev->{oom_kill}) ? $ev->{oom_kill} + 0 : undef;
                    my $oom_state = PVE::RAMManager::evaluate_oom_state(
                        $stats, $oom_baseline, $vmid);
                    $entry->{oom_state} = $oom_state->{state};
                    $entry->{delta_oom} = defined($oom_state->{delta_oom})
                        ? $oom_state->{delta_oom} + 0 : undef;
                    $entry->{delta_oom_kill} = defined($oom_state->{delta_oom_kill})
                        ? $oom_state->{delta_oom_kill} + 0 : undef;
                } else {
                    $entry->{max_mib} = 0;
                    $entry->{used} = 0;
                    $entry->{metric} = $params->{metric};
                    $entry->{metric_label} = 'non disponibile';
                }
            } else {
                my $conf = eval { PVE::LXC::Config->load_config($vmid) } // {};
                $entry->{max_mib} = $conf->{memory} // 0;
                $entry->{used} = 0;
            }

            push @$res, $entry;
        }

        return $res;
    },
});

__PACKAGE__->register_method({
    name => 'get_container',
    path => 'containers/{vmid}',
    method => 'GET',
    description => "Get the effective RAM Manager parameters of a container.",
    permissions => {
        check => ['perm', '/vms/{vmid}', ['VM.Audit']],
    },
    parameters => {
        additionalProperties => 0,
        properties => {
            vmid => $vmid_schema,
        },
    },
    returns => { type => 'object' },
    code => sub {
        my ($param) = @_;

        my $vmid = $param->{vmid};
        # Esistenza reale del guest: stessa fonte autorevole usata da PVE
        # (PVE::Cluster::get_vmlist, con cfs_update in guest_list) e stessa
        # convenzione di errore di PVE::API2::Replication per un guest
        # sconosciuto. Un CT spento resta presente nel vmlist: e' gestito.
        my $ids = PVE::RAMManager::guest_list();
        die "no such guest '$vmid'\n" if !defined($ids->{$vmid});
        die "VMID $vmid is not a container\n"
            if ($ids->{$vmid}->{type} // '') ne 'lxc';

        my $cfg = PVE::RAMManager::load_config();
        my ($params, $source) = PVE::RAMManager::get_container_params($cfg, $vmid);

        return {
            vmid => $vmid,
            params => $params,
            source => $source,
            override => $cfg->{containers}->{$vmid} // {},
            managed => PVE::RAMManager::is_managed($params) ? 1 : 0,
            controller => PVE::RAMManager::read_state()->{$vmid} // {},
        };
    },
});

__PACKAGE__->register_method({
    name => 'set_container',
    path => 'containers/{vmid}',
    method => 'PUT',
    description => "Set individual RAM Manager parameters for a container.",
    protected => 1,
    permissions => {
        check => ['perm', '/vms/{vmid}', ['VM.Config.Memory']],
    },
    parameters => {
        additionalProperties => 0,
        properties => {
            vmid => $vmid_schema,
            enabled => {
                type => 'boolean',
                optional => 1,
                description => "Explicitly enable dynamic management for this container.",
            },
            delete => {
                type => 'string',
                optional => 1,
                description => "Comma separated list of parameters to reset to global values.",
            },
            %$param_props,
        },
    },
    returns => { type => 'object' },
    code => sub {
        my ($param) = @_;

        my $vmid = $param->{vmid};
        my $patch = $expand_profile->($select_params->($param, 1));
        my $del = delete $patch->{_delete} // [];

        syslog('info', "rammanager[api]: PUT $vmid patch=" .
            join(',', map { "$_=$patch->{$_}" } sort keys %$patch));

        my $upd_ok = eval {
            PVE::RAMManager::update_config(sub {
                my ($cfg) = @_;

                my $ct = $cfg->{containers}->{$vmid} //= {};
                foreach my $k (@$del) {
                    delete $ct->{$k};
                }
                foreach my $k (keys %$patch) {
                    $ct->{$k} = $patch->{$k};
                }
                delete $cfg->{containers}->{$vmid} if !scalar(keys %$ct);
                return undef;
            });
            1;
        };
        if (!$upd_ok) {
            my $e = $@ || 'errore sconosciuto';
            syslog('err', "rammanager[api]: update_config fallito: $e");
            # Mai rispondere 200 con valori vecchi: l'utente deve vedere
            # l'errore, come in reset_container.
            die "salvataggio configurazione fallito: $e\n";
        }

        my $cfg = PVE::RAMManager::load_config();
        my ($params, $source) = PVE::RAMManager::get_container_params($cfg, $vmid);
        return { vmid => $vmid, params => $params, source => $source };
    },
});

__PACKAGE__->register_method({
    name => 'reset_container',
    path => 'containers/{vmid}',
    method => 'DELETE',
    description => "Reset a container to the global values (removes all overrides).",
    protected => 1,
    permissions => {
        check => ['perm', '/vms/{vmid}', ['VM.Config.Memory']],
    },
    parameters => {
        additionalProperties => 0,
        properties => {
            vmid => $vmid_schema,
        },
    },
    returns => { type => 'null' },
    code => sub {
        my ($param) = @_;

        PVE::RAMManager::update_config(sub {
            my ($cfg) = @_;
            delete $cfg->{containers}->{ $param->{vmid} };
            return undef;
        });

        # Coerenza con gli altri mutatori: anche il ripristino lascia
        # traccia nello storico append-only.
        PVE::RAMManager::history_add({
            actor => eval { PVE::RPCEnvironment::get()->get_user() } // 'root@pam',
            vmid => $param->{vmid},
            mode => 'reset',
            action => 'reset',
            result => 'reset',
        });

        return undef;
    },
});

# ---------------------------------------------------------------------------
# Azzeramento del contatore OOM
# ---------------------------------------------------------------------------
__PACKAGE__->register_method({
    name => 'reset_oom',
    path => 'oom/reset',
    method => 'POST',
    description => "Azzera la baseline OOM. Con 'vmid' azzera il solo "
        . "container indicato, senza 'vmid' azzera tutti. Il contatore "
        . "riparte da zero al prossimo ciclo del controller: gli OOM "
        . "gia' avvenuti non vengono piu' conteggiati come delta.",
    protected => 1,
    permissions => {
        check => ['perm', '/', ['Sys.Audit']],
    },
    parameters => {
        additionalProperties => 0,
        properties => {
            vmid => { %$vmid_schema, optional => 1 },
        },
    },
    returns => {
        type => 'object',
        properties => {
            removed => { type => 'integer' },
        },
    },
    code => sub {
        my ($param) = @_;

        my $removed = PVE::RAMManager::reset_oom_baseline($param->{vmid});
        if (!defined $removed || $removed < 0) {
            die "azzeramento della baseline OOM non riuscito\n";
        }

        PVE::RAMManager::history_add({
            actor => eval { PVE::RPCEnvironment::get()->get_user() } // 'root@pam',
            vmid => $param->{vmid} // 0,
            mode => 'reset_oom',
            action => 'reset_oom',
            result => 'ok',
        });

        return { removed => $removed + 0 };
    },
});

# ---------------------------------------------------------------------------
# Applicazione manuale dei parametri ai container selezionati
# ---------------------------------------------------------------------------
__PACKAGE__->register_method({
    name => 'apply_to_containers',
    path => 'apply',
    method => 'POST',
    description => "Apply parameters to the explicitly selected containers. "
        . "Containers not listed are never modified.",
    protected => 1,
    permissions => {
        check => ['perm', '/', ['Sys.Modify']],
    },
    parameters => {
        additionalProperties => 0,
        properties => {
            vmids => {
                type => 'string',
                description => "Comma separated list of container IDs.",
            },
            # Parametri da applicare (come nella finestra "Configura
            # selezionati" della WebGUI): stesso insieme accettato da
            # PUT /containers/{vmid}. La WebGUI li invia come stringa
            # JSON: il protocollo API2 url-encoded non trasporta oggetti
            # annidati (un hash annidato verrebbe serializzato con le
            # chiavi a parentesi quadre e rifiutato dallo schema).
            params => {
                type => 'string',
                optional => 1,
                description => "JSON encoded object with the parameters to apply.",
            },
            enable => {
                type => 'boolean',
                optional => 1,
                description => "Shortcut: enable/disable dynamic management.",
            },
        },
    },
    returns => { type => 'object' },
    code => sub {
        my ($param) = @_;

        # split_list e' context-sensitive: in contesto scalare restituisce
        # il NUMERO di elementi, non l'arrayref. Va racchiuso in una lista.
        my @vmids = PVE::Tools::split_list($param->{vmids} // '');
        my $vmids = \@vmids;
        raise_param_exc({ vmids => "no container selected" }) if !scalar(@$vmids);

        # Accetta la stringa JSON inviata dalla WebGUI, un hash diretto
        # (chiamanti interni) e il vecchio `enable` booleano.
        my $src = {};
        if (defined($param->{params}) && $param->{params} ne '') {
            if (ref($param->{params}) eq 'HASH') {
                $src = $param->{params};
            } else {
                my $dec = eval { decode_json($param->{params}) };
                raise_param_exc({ params => "JSON non valido" })
                    if !$dec || ref($dec) ne 'HASH';
                $src = $dec;
            }
        }
        my $patch = $select_params->($src, 1);
        my $del = delete $patch->{_delete} // [];
        if (defined($param->{enable}) && !exists $src->{enabled}) {
            $patch->{enabled} = $param->{enable} ? 1 : 0;
        }

        my $changed = [];
        PVE::RAMManager::update_config(sub {
            my ($cfg) = @_;
            foreach my $vmid (@$vmids) {
                next if $vmid !~ m/^(\d+)$/;
                my $v = $1;
                my $cur = $cfg->{containers}->{$v} // {};
                foreach my $k (keys %$patch) {
                    $cur->{$k} = $patch->{$k};
                }
                foreach my $k (@$del) {
                    delete $cur->{$k};
                }
                # Un container senza alcun parametro non ha senso: si
                # elimina l'override vuoto per non lasciare residui.
                if (scalar(keys %$cur)) {
                    $cfg->{containers}->{$v} = $cur;
                } else {
                    delete $cfg->{containers}->{$v};
                }
                push @$changed, $v;
            }
            return undef;
        });

        return { changed => $changed };
    },
});

# ---------------------------------------------------------------------------
# Evaluazione manuale (monitor: nessuna scrittura)
# ---------------------------------------------------------------------------
__PACKAGE__->register_method({
    name => 'evaluate',
    path => 'evaluate',
    method => 'POST',
    description => "Evaluate the selected containers and return the planned actions "
        . "without applying them.",
    protected => 1,
    permissions => {
        check => ['perm', '/', ['Sys.Audit']],
    },
    parameters => {
        additionalProperties => 0,
        properties => {
            vmids => {
                type => 'string',
                optional => 1,
                description => "Comma separated list of container IDs (default: all managed).",
            },
        },
    },
    returns => { type => 'array', items => { type => 'object' } },
    code => sub {
        my ($param) = @_;

        my $only = $param->{vmids}
            ? [PVE::Tools::split_list($param->{vmids})] : undef;
        my $cfg = PVE::RAMManager::load_config();
        my $host = PVE::RAMManager::host_memory();
        my $ids = PVE::RAMManager::guest_list();

        my $res = [];
        foreach my $vmid (sort { $a <=> $b } keys %$ids) {
            my $ct = $ids->{$vmid};
            next if ($ct->{type} // '') ne 'lxc';
            next if $only && !grep { $_ == $vmid } @$only;
            next if !PVE::RAMManager::is_running($vmid);

            my $params = PVE::RAMManager::get_container_params($cfg, $vmid);
            next if !PVE::RAMManager::is_managed($params);

            my $stats = eval { PVE::RAMManager::read_memory_stats($vmid) };
            next if !$stats;

            my $d = PVE::RAMManager::decide(
                $stats, $params, $host->{available}, $params->{metric},
            );
            push @$res, {
                # vmid numerico: lo stesso tipo di /status (D11).
                vmid => $vmid + 0,
                action => $d->{action},
                state => $d->{state} // 'unknown',
                reason => $d->{reason},
                current_mib => $d->{current} ? int($d->{current} / 1048576) : 0,
                # target: se c'e' una proposta e' la nuova dimensione; se non
                # c'e' variazione il target e' il limite corrente, non null
                # (D12). La UI mostra sempre un valore e lo stato spiega il
                # perche' non si muove nulla.
                target_mib => (($d->{action} // '') eq 'increase'
                               || ($d->{action} // '') eq 'decrease')
                    ? ($d->{new_mib} // 0)
                    : ($d->{current} ? int($d->{current} / 1048576) : 0),
                new_mib => $d->{new_mib} // 0,
                used_mib => int(PVE::RAMManager::used_bytes($stats, $params->{metric})
                                / 1048576 + 0.5),
                # Precisione coerente con /status: due decimali (D13).
                used_pct => sprintf('%.2f', $d->{used_pct} // 0) + 0,
                floor_mib => $d->{floor} ? int($d->{floor} / 1048576 + 0.5) : undef,
            };
        }

        return $res;
    },
});

# ---------------------------------------------------------------------------
# Storico
# ---------------------------------------------------------------------------
__PACKAGE__->register_method({
    name => 'history',
    path => 'history',
    method => 'GET',
    description => "Get the RAM adjustment history.",
    permissions => {
        check => ['perm', '/', ['Sys.Audit']],
    },
    parameters => {
        additionalProperties => 0,
        properties => {
            limit => {
                type => 'integer',
                optional => 1,
                minimum => 1,
                maximum => 10000,
                default => 500,
            },
            vmid => { %$vmid_schema, optional => 1 },
        },
    },
    returns => { type => 'array', items => { type => 'object' } },
    code => sub {
        my ($param) = @_;
        return PVE::RAMManager::history_read(
            limit => $param->{limit},
            vmid => $param->{vmid},
        );
    },
});

# ---------------------------------------------------------------------------
# Indice
# ---------------------------------------------------------------------------
# path => '' definisce la radice /api2/json/rammanager. Deve esistere un solo
# metodo con path vuoto: un secondo provoca "duplicate method definition" e
# impedisce l'avvio di pvedaemon (verificato).
__PACKAGE__->register_method({
    name => 'index',
    path => '',
    method => 'GET',
    description => "RAM Manager API index.",
    permissions => {
        user => 'all',
    },
    parameters => {
        additionalProperties => 0,
        properties => {},
    },
    returns => {
        type => 'array',
        items => {
            type => 'object',
            properties => {
                name => { type => 'string' },
            },
        },
        links => [{ rel => 'child', href => "{name}" }],
    },
    code => sub {
        my ($param) = @_;

        return [
            { name => 'config' },
            { name => 'containers' },
            { name => 'groups' },
            { name => 'plan' },
            { name => 'pending' },
            { name => 'profiles' },
            { name => 'apply' },
            { name => 'evaluate' },
            { name => 'history' },
            { name => 'rrddata' },
        ];
    },
});

# ---------------------------------------------------------------------------
# Applicazione di un profilo
#
# Un profilo e' un insieme di parametri VERIFICABILI. L'applicazione scrive
# quei valori sul livello scelto (globale, gruppo o singolo container) in
# un'unica operazione atomica: nessuna scrittura parziale se qualcosa va
# storto. Non inventa parametri: usa $PROFILES del core.
# ---------------------------------------------------------------------------
__PACKAGE__->register_method({
    name => 'apply_profile',
    path => 'profiles/apply',
    method => 'POST',
    description => "Apply an orchestration profile to global, a group or a container.",
    protected => 1,
    permissions => {
        check => ['perm', '/', ['Sys.Modify']],
    },
    parameters => {
        additionalProperties => 0,
        properties => {
            profile => {
                type => 'string',
                description => "Profile name.",
            },
            target => {
                type => 'string',
                enum => ['global', 'group', 'container'],
                description => "Where the profile is applied.",
            },
            group => {
                type => 'string',
                maxLength => 64,
                optional => 1,
                description => "Group name, required when target=group.",
            },
            vmids => {
                type => 'string',
                optional => 1,
                description => "Comma separated VMIDs, required when "
                    . "target=container.",
            },
        },
    },
    returns => { type => 'object' },
    code => sub {
        my ($param) = @_;

        # Validazione parametrica (400), non eccezione interna (500).
        my $vals = PVE::RAMManager::profile_values($param->{profile});
        raise_param_exc({ profile => "profilo sconosciuto: $param->{profile}" })
            if !$vals;
        my $target = $param->{target};

        my $touched = [];

        PVE::RAMManager::update_config(sub {
            my ($cfg) = @_;

            if ($target eq 'global') {
                foreach my $k (keys %$vals) {
                    $cfg->{global}->{$k} = $vals->{$k};
                }
                $cfg->{global}->{profile} = $param->{profile};
                push @$touched, 'global';
            } elsif ($target eq 'group') {
                my $g = $param->{group}
                    // die "group richiesto con target=group\n";
                my $grp = $cfg->{groups}->{$g} //= {};
                foreach my $k (keys %$vals) {
                    $grp->{$k} = $vals->{$k};
                }
                $grp->{profile} = $param->{profile};
                push @$touched, "group:$g";
            } else {
                my @ids = PVE::Tools::split_list($param->{vmids} // '');
                my $ids = \@ids;
                die "vmids richiesto con target=container\n" if !@$ids;
                foreach my $vmid (@$ids) {
                    next if $vmid !~ m/^\d+$/;
                    my $ct = $cfg->{containers}->{$vmid} //= {};
                    foreach my $k (keys %$vals) {
                        $ct->{$k} = $vals->{$k};
                    }
                    $ct->{profile} = $param->{profile};
                    push @$touched, "container:$vmid";
                }
            }
            return $cfg;
        });

        PVE::RAMManager::history_add({
            actor => eval { PVE::RPCEnvironment::get()->get_user() } // 'root@pam',
            vmid => $target eq 'container' ? $param->{vmids} : undef,
            mode => 'profile',
            action => 'apply_profile',
            result => 'applied',
            reason => "profilo $param->{profile} applicato a $target",
        });

        return { profile => $param->{profile}, target => $target,
                 applied => $touched, values => $vals };
    },
});

# ---------------------------------------------------------------------------
# Serie temporale per i grafici nativi (proxmoxRRDChart)
# ---------------------------------------------------------------------------
__PACKAGE__->register_method({
    name => 'rrddata',
    path => 'rrddata',
    method => 'GET',
    description => "Get the RAM Manager time series for native charts.",
    permissions => {
        check => ['perm', '/', ['Sys.Audit']],
    },
    parameters => {
        additionalProperties => 0,
        properties => {
            timeframe => {
                type => 'string',
                enum => ['hour', 'day', 'week', 'month', 'year'],
                optional => 1,
                default => 'hour',
                description => "Timeframe selection.",
            },
            cf => {
                type => 'string',
                enum => ['AVERAGE', 'MAX'],
                optional => 1,
                default => 'AVERAGE',
                description => "Consolidation function (accepted for "
                    . "compatibility with proxmoxRRDTypeSelector).",
            },
        },
    },
    returns => { type => 'array', items => { type => 'object' } },
    code => sub {
        my ($param) = @_;

        my $rows = PVE::RAMManager::rrd_read(
            timeframe => $param->{timeframe} // 'hour',
        );

        # Il selettore nativo PVE emette 'time' in millisecondi: la serie
        # viene restituita cosi' com'e', gia' nel formato atteso.
        return $rows;
    },
});

# ---------------------------------------------------------------------------
# Profili, priorita', gruppi
# ---------------------------------------------------------------------------
__PACKAGE__->register_method({
    name => 'profiles',
    path => 'profiles',
    method => 'GET',
    description => "List the available orchestration profiles and priorities.",
    permissions => {
        check => ['perm', '/', ['Sys.Audit']],
    },
    parameters => {
        additionalProperties => 0,
        properties => {},
    },
    returns => { type => 'object' },
    code => sub {
        return {
            profiles => PVE::RAMManager::list_profiles(),
            priorities => PVE::RAMManager::list_priorities(),
        };
    },
});

# Costruisce le righe usate dal piano: parametri risolti + metriche reali.
my $build_plan_rows = sub {
    my ($cfg, $param) = @_;

    my $ids = PVE::RAMManager::guest_list();
    my $rows = [];
    # Baseline OOM e picco recente persistiti: condivisi da tutte le righe
    # del piano, letti una sola volta per non ripetere I/O.
    my $baseline = PVE::RAMManager::load_oom_baseline();
    my $peak_win = PVE::RAMManager::load_peak_window();

    foreach my $vmid (sort { $a <=> $b } keys %$ids) {
        my $ct = $ids->{$vmid};
        next if ($ct->{type} // '') ne 'lxc';
        next if defined($param->{vmid}) && $param->{vmid} != $vmid;
        next if !PVE::RAMManager::is_running($vmid);

        my ($params) =
            PVE::RAMManager::get_container_params($cfg, $vmid, $ct->{node});
        next if !PVE::RAMManager::is_managed($params);

        my $stats = eval { PVE::RAMManager::read_memory_stats($vmid) };
        next if !$stats;

        # Stato OOM rispetto alla baseline persistita: la pagina di piano
        # deve classificare i container come la pagina di stato (D06).
        # Senza questo, un container protetto apparirebbe come un normale
        # 'nessuna azione'.
        my $oom = PVE::RAMManager::evaluate_oom_state(
            $stats, $baseline, $vmid,
        );
        $params->{oom_state} = $oom->{state};
        $params->{oom_block} = ($oom->{state} eq 'nuovo'
                                 || $oom->{state} eq 'non_verificabile') ? 1 : 0;
        # Delta OOM rispetto alla baseline: alimentano la colonna "OOM"
        # della pagina Orchestration. Il cumulativo da solo non dice nulla
        # sull'attualita' del problema.
        $params->{delta_oom} = $oom->{delta_oom}
            if defined $oom->{delta_oom};
        $params->{delta_oom_kill} = $oom->{delta_oom_kill}
            if defined $oom->{delta_oom_kill};

        # Picco recente persistito: se disponibile, entra nel fabbisogno.
        my $rp = PVE::RAMManager::peak_window_max($peak_win, $vmid);
        $params->{recent_peak} = $rp if $rp > 0;
        # Picco osservato dal controller (V21): riferimento di fabbisogno
        # con origine temporale nota, usato al posto del cumulativo del
        # kernel quando esiste.
        my $op = PVE::RAMManager::observed_peak_max($peak_win, $vmid);
        $params->{observed_peak} = $op if $op > 0;

        my $lxc_conf = eval { PVE::LXC::Config->load_config($vmid) } // {};
        push @$rows, {
            vmid => $vmid,
            name => $lxc_conf->{hostname},
            node => $ct->{node},
            params => $params,
            stats => $stats,
        };
    }
    return $rows;
};

__PACKAGE__->register_method({
    name => 'plan',
    path => 'plan',
    method => 'GET',
    description => "Compute an elastic memory orchestration plan (dry-run).",
    permissions => {
        check => ['perm', '/', ['Sys.Audit']],
    },
    parameters => {
        additionalProperties => 0,
        properties => {
            vmid => { %$vmid_schema, optional => 1 },
        },
    },
    returns => { type => 'object' },
    code => sub {
        my ($param) = @_;

        my $cfg = PVE::RAMManager::load_config();
        my $host = PVE::RAMManager::host_memory();
        my $rows = &$build_plan_rows($cfg, $param);

        my $plan = PVE::RAMManager::plan($rows, $host);
        $plan->{nodename} = PVE::INotify::nodename();
        $plan->{host} = $host;
        return $plan;
    },
});

__PACKAGE__->register_method({
    name => 'apply_plan',
    path => 'plan/apply',
    method => 'POST',
    description => "Apply the computed orchestration plan for the selected "
        . "containers immediately (hotplug).",
    protected => 1,
    permissions => {
        check => ['perm', '/', ['Sys.Modify']],
    },
    parameters => {
        additionalProperties => 0,
        properties => {
            vmids => {
                type => 'string',
                description => "Comma separated list of container IDs.",
            },
        },
    },
    returns => { type => 'object' },
    code => sub {
        my ($param) = @_;

        my @sel = PVE::Tools::split_list($param->{vmids} // '');
        raise_param_exc({ vmids => "no container selected" })
            if !scalar(@sel);
        my %want = map { $_ => 1 } @sel;

        # Il piano viene ricalcolato sul server: i target non vengono mai
        # accettati dal client.
        my $cfg = PVE::RAMManager::load_config();
        my $host = PVE::RAMManager::host_memory();
        my $rows = &$build_plan_rows($cfg, {});
        my $plan = PVE::RAMManager::plan($rows, $host);

        my %target_pct;
        foreach my $r (@$rows) {
            $target_pct{ $r->{vmid} } = $r->{params}->{target_pct} // 90;
        }

        my $actor = eval { PVE::RPCEnvironment::get()->get_user() } // 'root@pam';
        my $rpcenv = PVE::RPCEnvironment->get();
        my $user = $rpcenv->get_user();

        my ($applied, $errors) = ([], []);
        foreach my $e (@{ $plan->{entries} // [] }) {
            next if !$want{ $e->{vmid} };
            my $action = $e->{action} // '';
            next if $action ne 'increase' && $action ne 'decrease';
            next if !defined($e->{target_mib});

            # La RAM del guest si modifica solo con VM.Config.Memory su
            # /vms/{vmid} (stesso privilegio di approve e set_container).
            my $allowed = eval {
                $rpcenv->check($user, "/vms/$e->{vmid}",
                    ['VM.Config.Memory'], 1);
            } // 0;
            if (!$allowed) {
                push @$errors, "CT $e->{vmid}: permesso negato (VM.Config.Memory)";
                next;
            }

            my $ok = eval {
                PVE::RAMManager::apply_memory($e->{vmid}, $e->{target_mib});
                PVE::RAMManager::verify_memory($e->{vmid}, $e->{target_mib});
                1;
            };
            if (!$ok) {
                my $err = $@ || 'errore sconosciuto';
                chomp $err;
                push @$errors, "CT $e->{vmid}: $err";
                PVE::RAMManager::history_add({
                    actor => $actor,
                    vmid => $e->{vmid},
                    mode => 'manual',
                    action => $action,
                    old_mib => $e->{current_mib},
                    new_mib => $e->{target_mib},
                    used_mib => $e->{used_mib},
                    used_pct => $e->{used_pct},
                    target_pct => $target_pct{ $e->{vmid} },
                    reason => $e->{reason},
                    result => 'error',
                    error => $err,
                });
                next;
            }

            PVE::RAMManager::history_add({
                actor => $actor,
                vmid => $e->{vmid},
                mode => 'manual',
                action => $action,
                old_mib => $e->{current_mib},
                new_mib => $e->{target_mib},
                used_mib => $e->{used_mib},
                used_pct => $e->{used_pct},
                target_pct => $target_pct{ $e->{vmid} },
                reason => $e->{reason},
                result => 'applied',
            });
            push @$applied, $e->{vmid};
        }

        return { applied => $applied, errors => $errors };
    },
});

__PACKAGE__->register_method({
    name => 'get_groups',
    path => 'groups',
    method => 'GET',
    description => "List logical container groups with aggregate statistics.",
    permissions => {
        check => ['perm', '/', ['Sys.Audit']],
    },
    parameters => {
        additionalProperties => 0,
        properties => {},
    },
    returns => { type => 'array', items => { type => 'object' } },
    code => sub {
        my $cfg = PVE::RAMManager::load_config();
        my $ids = PVE::RAMManager::guest_list();

        # Righe compatte per il calcolo dei totali di gruppo.
        my $rows = [];
        foreach my $vmid (sort { $a <=> $b } keys %$ids) {
            my $ct = $ids->{$vmid};
            next if ($ct->{type} // '') ne 'lxc';

            my ($params) = PVE::RAMManager::get_container_params(
                $cfg, $vmid, $ct->{node},
            );
            my $row = {
                vmid => $vmid,
                group => $params->{group} // '',
                max_mib => 0,
                used_mib => 0,
            };
            if (PVE::RAMManager::is_running($vmid)) {
                my $stats = eval { PVE::RAMManager::read_memory_stats($vmid) };
                if ($stats) {
                    my $cur = $stats->{max} eq 'max' ? 0 : $stats->{max};
                    $row->{max_mib} = int($cur / 1048576);
                    $row->{used_mib} = int(
                        (PVE::RAMManager::used_bytes($stats, $params->{metric}) // 0)
                            / 1048576
                    );
                }
            }
            push @$rows, $row;
        }

        my $res = [];
        foreach my $name (sort keys %{ $cfg->{groups} // {} }) {
            push @$res, PVE::RAMManager::group_usage($cfg, $name, $rows);
        }
        return $res;
    },
});

__PACKAGE__->register_method({
    name => 'create_group',
    path => 'groups',
    method => 'POST',
    description => "Create a container group.",
    protected => 1,
    permissions => {
        check => ['perm', '/', ['Sys.Modify']],
    },
    parameters => {
        additionalProperties => 0,
        properties => {
            name => {
                type => 'string',
                maxLength => 64,
                pattern => '[A-Za-z0-9_.-]+',
                description => "Group name.",
            },
            label => {
                type => 'string',
                maxLength => 128,
                optional => 1,
                description => "Human readable label.",
            },
            quota => {
                type => 'integer',
                minimum => 0,
                optional => 1,
                description => "Aggregate memory quota for the group, in MiB.",
            },
            %$param_props,
        },
    },
    returns => { type => 'null' },
    code => sub {
        my ($param) = @_;
        my $name = $param->{name};

        my $patch = $expand_profile->(&$select_params($param, 0));
        $patch->{quota} = $param->{quota} + 0 if exists $param->{quota};
        $patch->{label} = $param->{label} if exists $param->{label};
        my $del = delete $patch->{_delete};

        PVE::RAMManager::update_config(sub {
            my ($cfg) = @_;
            die "gruppo '$name' gia' esistente\n"
                if exists $cfg->{groups}->{$name};
            my $g = $cfg->{groups}->{$name} = {};
            foreach my $k (keys %$patch) {
                $g->{$k} = $patch->{$k};
            }
            foreach my $k (@{ $del // [] }) {
                delete $g->{$k} if $k ne '';
            }
            return $cfg;
        });

        return undef;
    },
});

__PACKAGE__->register_method({
    name => 'set_group',
    path => 'groups/{name}',
    method => 'PUT',
    description => "Create or update a container group.",
    protected => 1,
    permissions => {
        check => ['perm', '/', ['Sys.Modify']],
    },
    parameters => {
        additionalProperties => 0,
        properties => {
            name => {
                type => 'string',
                maxLength => 64,
                pattern => '[A-Za-z0-9_.-]+',
                description => "Group name.",
            },
            label => {
                type => 'string',
                maxLength => 128,
                optional => 1,
                description => "Human readable label.",
            },
            quota => {
                type => 'integer',
                minimum => 0,
                optional => 1,
                description => "Aggregate memory quota for the group, in MiB.",
            },
            %$param_props,
        },
    },
    returns => { type => 'null' },
    code => sub {
        my ($param) = @_;
        my $name = $param->{name};

        my $patch = $expand_profile->(&$select_params($param, 0));
        $patch->{quota} = $param->{quota} + 0 if exists $param->{quota};
        $patch->{label} = $param->{label} if exists $param->{label};
        my $del = delete $patch->{_delete};

        PVE::RAMManager::update_config(sub {
            my ($cfg) = @_;
            my $g = $cfg->{groups}->{$name} //= {};
            foreach my $k (keys %$patch) {
                $g->{$k} = $patch->{$k};
            }
            foreach my $k (@{ $del // [] }) {
                delete $g->{$k} if $k ne '';
            }
            return $cfg;
        });

        return undef;
    },
});

__PACKAGE__->register_method({
    name => 'delete_group',
    path => 'groups/{name}',
    method => 'DELETE',
    description => "Delete a group. Containers keep their own overrides.",
    protected => 1,
    permissions => {
        check => ['perm', '/', ['Sys.Modify']],
    },
    parameters => {
        additionalProperties => 0,
        properties => {
            name => {
                type => 'string',
                maxLength => 64,
                pattern => '[A-Za-z0-9_.-]+',
            },
        },
    },
    returns => { type => 'null' },
    code => sub {
        my ($param) = @_;

        PVE::RAMManager::update_config(sub {
            my ($cfg) = @_;
            delete $cfg->{groups}->{ $param->{name} };
            # I container che puntavano al gruppo tornano a ereditare
            # dal nodo/globale: l'appartenenza non resta appesa.
            foreach my $vmid (keys %{ $cfg->{containers} // {} }) {
                my $ct = $cfg->{containers}->{$vmid};
                delete $ct->{group} if ($ct->{group} // '') eq $param->{name};
            }
            return $cfg;
        });

        return undef;
    },
});

# ---------------------------------------------------------------------------
# Approvazioni manuali
# ---------------------------------------------------------------------------
__PACKAGE__->register_method({
    name => 'pending',
    path => 'pending',
    method => 'GET',
    description => "List memory changes waiting for manual approval.",
    permissions => {
        check => ['perm', '/', ['Sys.Audit']],
    },
    parameters => {
        additionalProperties => 0,
        properties => {},
    },
    returns => { type => 'array', items => { type => 'object' } },
    code => sub {
        my $d = PVE::RAMManager::read_pending();
        return [map { $d->{$_} } sort { $a <=> $b } keys %$d];
    },
});

__PACKAGE__->register_method({
    name => 'approve',
    path => 'pending/{vmid}',
    method => 'POST',
    description => "Approve a pending memory change and apply it.",
    protected => 1,
    permissions => {
        check => ['perm', '/vms/{vmid}', ['VM.Config.Memory']],
    },
    parameters => {
        additionalProperties => 0,
        properties => {
            vmid => $vmid_schema,
        },
    },
    returns => { type => 'null' },
    code => sub {
        my ($param) = @_;
        my $vmid = $param->{vmid};

        my $d = PVE::RAMManager::read_pending();
        my $p = $d->{$vmid} // die "nessuna proposta in attesa per CT $vmid\n";

        PVE::RAMManager::apply_memory($vmid, $p->{new_mib});
        my $ver = PVE::RAMManager::verify_memory($vmid, $p->{new_mib});

        my $actor = eval { PVE::RPCEnvironment::get()->get_user() } // 'root@pam';

        # Lo storico non mente: in caso di disallineamento config/cgroup
        # l'esito registrato e' 'mismatch' con il motivo.
        my %hist = (
            actor => $actor,
            vmid => $vmid,
            mode => 'approval',
            action => $p->{action},
            old_mib => $p->{old_mib},
            new_mib => $p->{new_mib},
            used_mib => $p->{used_mib},
            used_pct => $p->{used_pct},
            target_pct => $p->{target_pct},
            reason => $p->{reason},
            result => ($ver && $ver->{ok}) ? 'applied' : 'mismatch',
        );
        $hist{error} = $ver->{reason} if $ver && !$ver->{ok};
        PVE::RAMManager::history_add(\%hist);

        PVE::RAMManager::pending_remove($vmid);
        return undef;
    },
});

__PACKAGE__->register_method({
    name => 'reject',
    path => 'pending/{vmid}',
    method => 'DELETE',
    description => "Reject a pending memory change.",
    protected => 1,
    permissions => {
        check => ['perm', '/vms/{vmid}', ['VM.Config.Memory']],
    },
    parameters => {
        additionalProperties => 0,
        properties => {
            vmid => $vmid_schema,
        },
    },
    returns => { type => 'null' },
    code => sub {
        my ($param) = @_;
        my $vmid = $param->{vmid};

        my $d = PVE::RAMManager::read_pending();
        my $p = $d->{$vmid};
        PVE::RAMManager::pending_remove($vmid, 'reject');

        if ($p) {
            PVE::RAMManager::history_add({
                actor => eval { PVE::RPCEnvironment::get()->get_user() } // 'root@pam',
                vmid => $vmid,
                mode => 'approval',
                action => $p->{action},
                old_mib => $p->{old_mib},
                new_mib => $p->{new_mib},
                result => 'rejected',
                reason => 'proposta rifiutata dall amministratore',
            });
        }
        return undef;
    },
});

1;
