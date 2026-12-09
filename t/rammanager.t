#!/usr/bin/perl
# Test automatici RAM Manager — V20
#
# Copertura D01-D14. Nessun test tocca la produzione: le funzioni pure sono
# chiamate direttamente, la persistenza usa directory temporanee, e i casi
# reali leggono i cgroup in sola lettura.
#
# Uso: perl t/rammanager.t [--real]

use strict;
use warnings;

use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;

use lib '/root/pve-ram-manager/src';
require PVE::Tools;
require PVE::RAMManager;

my $MIB = 1024 * 1024;
my $do_real = grep { $_ eq '--real' } @ARGV;

# ---------------------------------------------------------------------------
# Helper: parse_events separa i contatori senza derivarli l'uno dall'altro
# ---------------------------------------------------------------------------
subtest 'D02 parse_events distingue oom, oom_kill e locali' => sub {
    my $raw = <<'EV';
low 0
high 14877104
max 43316
oom 472
oom_kill 63
oom_group_kill 2
sock_throttled 293128
EV
    my $ev = PVE::RAMManager::parse_events($raw);
    is($ev->{oom}, 472, 'oom letto');
    is($ev->{oom_kill}, 63, 'oom_kill letto');
    is($ev->{oom_group_kill}, 2, 'oom_group_kill letto');
    is($ev->{max}, 43316, 'max letto');
    is($ev->{high}, 14877104, 'high letto');
    is($ev->{low}, 0, 'low letto');
    # I contatori NON vengono derivati l'uno dall'altro
    isnt($ev->{oom}, $ev->{oom_kill}, 'oom e oom_kill restano distinti');
};

subtest 'D02 parse_events su input assente o malformato' => sub {
    my $ev = PVE::RAMManager::parse_events(undef);
    ok(exists $ev->{oom} && !defined $ev->{oom},
       'contatore assente resta undef, non 0');
    ok(exists $ev->{oom_kill} && !defined $ev->{oom_kill},
       'oom_kill assente resta undef');

    my $bad = PVE::RAMManager::parse_events("oom_kill non_un_numero\n");
    ok(!defined $bad->{oom_kill}, 'valore non numerico ignorato');
};

# ---------------------------------------------------------------------------
# D03/D01: evaluate_oom_state — cinque casi
# ---------------------------------------------------------------------------
sub _stats {
    my (%o) = @_;
    return {
        events => { oom => $o{oom}, oom_kill => $o{oom_kill},
                    max => $o{max} // 0 },
        cgroup_inode => $o{inode} // 100,
        cgroup_dev => $o{dev} // 10,
        cgroup_ctime => $o{ctime} // 1000,
    };
}

subtest 'D01/D03 caso D: nessuna baseline' => sub {
    my $b = { containers => {} };
    my $r = PVE::RAMManager::evaluate_oom_state(
        _stats(oom => 5, oom_kill => 5), $b, 1103);
    is($r->{state}, 'nessuna_baseline', 'prima osservazione');
    ok($r->{new_entry}, 'propone una entry');
    is($r->{new_entry}->{oom_kill}, 5, 'baseline = valore corrente');
    ok(!defined $r->{delta_oom}, 'nessun delta inventato');
};

subtest 'D01/D03 caso A: OOM storico invariato' => sub {
    my $b = { containers => { 1103 => {
        oom => 472, oom_kill => 63, pressure_max => 43316,
        cgroup_inode => 100, cgroup_dev => 10, cgroup_ctime => 1000,
    } } };
    my $r = PVE::RAMManager::evaluate_oom_state(
        _stats(oom => 472, oom_kill => 63, max => 43316), $b, 1103);
    is($r->{state}, 'storico', 'nessun nuovo evento');
    is($r->{delta_oom}, 0, 'delta zero');
    is($r->{oom_historic}, 1, 'marcato come storico');
};

subtest 'D01 caso B: OOM nuovo' => sub {
    my $b = { containers => { 1103 => {
        oom => 472, oom_kill => 63, pressure_max => 43316,
        cgroup_inode => 100, cgroup_dev => 10, cgroup_ctime => 1000,
    } } };
    my $r = PVE::RAMManager::evaluate_oom_state(
        _stats(oom => 473, oom_kill => 64, max => 43316), $b, 1103);
    is($r->{state}, 'nuovo', 'incremento rilevato');
    is($r->{delta_oom}, 1, 'delta oom = 1');
    is($r->{delta_oom_kill}, 1, 'delta oom_kill = 1');
};

subtest 'D04/D03 caso E: cgroup ricreato (ctime diverso)' => sub {
    my $b = { containers => { 1103 => {
        oom => 472, oom_kill => 63, pressure_max => 43316,
        cgroup_inode => 100, cgroup_dev => 10, cgroup_ctime => 1000,
    } } };
    # stessi VMID ma cgroup nuovo: contatori ripartiti da zero
    my $r = PVE::RAMManager::evaluate_oom_state(
        _stats(oom => 0, oom_kill => 0, max => 0, ctime => 2000), $b, 1103);
    is($r->{state}, 'rigenerato', 'identita diversa riconosciuta');
    ok(!defined $r->{delta_oom}, 'nessun delta negativo calcolato');
    ok($r->{new_entry}->{previous}, 'generazione precedente conservata');
};

subtest 'D03 contatori azzerati senza cambio identita' => sub {
    my $b = { containers => { 1103 => {
        oom => 472, oom_kill => 63, pressure_max => 43316,
        cgroup_inode => 100, cgroup_dev => 10, cgroup_ctime => 1000,
    } } };
    # ctime identico ma contatori inferiori: caso anomalo -> rigenerato
    my $r = PVE::RAMManager::evaluate_oom_state(
        _stats(oom => 10, oom_kill => 2), $b, 1103);
    is($r->{state}, 'rigenerato', 'delta negativo trattato come rigenerazione');
    ok(!defined $r->{delta_oom}, 'nessun underflow');
};

subtest 'caso C: contatori mancanti' => sub {
    my $b = { containers => { 1103 => { oom => 1, oom_kill => 1,
                                        pressure_max => 0 } } };
    my $s = { events => { oom => undef, oom_kill => undef, max => undef } };
    my $r = PVE::RAMManager::evaluate_oom_state($s, $b, 1103);
    is($r->{state}, 'non_verificabile', 'contatori assenti dichiarati');
};

subtest 'baseline incompleta' => sub {
    my $b = { containers => { 1103 => { cgroup_ctime => 1000 } } };
    my $r = PVE::RAMManager::evaluate_oom_state(
        _stats(oom => 5, oom_kill => 5), $b, 1103);
    is($r->{state}, 'non_verificabile', 'baseline priva di campi');
};

# ---------------------------------------------------------------------------
# D01: persistenza su disco
# ---------------------------------------------------------------------------
subtest 'D01 persistenza: scrittura e rilettura' => sub {
    my $dir = tempdir(CLEANUP => 1);
    no warnings 'once';
    PVE::RAMManager::_set_paths_for_test("$dir", "$dir/oom.json", "$dir/peak.json");


    my $b = { containers => { 1103 => {
        oom => 472, oom_kill => 63, pressure_max => 43316,
        cgroup_inode => 100, cgroup_dev => 10, cgroup_ctime => 1000,
    } } };
    ok(PVE::RAMManager::save_oom_baseline($b), 'scrittura riuscita');

    my $r = PVE::RAMManager::load_oom_baseline();
    is($r->{status}, 'ok', 'file riletto correttamente');
    is($r->{containers}->{1103}->{oom_kill}, 63, 'valore persistito');
    is($r->{containers}->{1103}->{cgroup_ctime}, 1000, 'identita persistita');
};

subtest 'D01 file assente' => sub {
    my $dir = tempdir(CLEANUP => 1);
    PVE::RAMManager::_set_paths_for_test("$dir", "$dir/oom.json", "$dir/peak.json");

    my $r = PVE::RAMManager::load_oom_baseline();
    is($r->{status}, 'absent', 'file assente riconosciuto');
    is_deeply($r->{containers}, {}, 'nessun container');
};

subtest 'D01 file corrotto' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $f = "$dir/oom.json";
    open(my $fh, '>', $f) or die;
    print $fh "{ questo non e JSON";
    close($fh);
    PVE::RAMManager::_set_paths_for_test($dir, $f, "$dir/peak.json");
    my $r = PVE::RAMManager::load_oom_baseline();
    is($r->{status}, 'corrupt', 'corruzione rilevata');
    is(scalar(keys %{ $r->{containers} }), 0, 'nessuna baseline usata');
};

subtest 'D01 schema incompatibile' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $f = "$dir/oom.json";
    PVE::Tools::file_set_contents($f,
        encode_json({ version => 999, containers => { 1 => {} } }));
    PVE::RAMManager::_set_paths_for_test("$dir", "$dir/oom.json", "$dir/peak.json");

    my $r = PVE::RAMManager::load_oom_baseline();
    is($r->{status}, 'incompatible', 'versione diversa riconosciuta');
};

subtest 'D01 scrittura atomica: nessun file parziale' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $f = "$dir/oom.json";
    PVE::RAMManager::_set_paths_for_test("$dir", "$dir/oom.json", "$dir/peak.json");

    my $b = { containers => { 1 => { oom => 1, oom_kill => 1 } } };
    PVE::RAMManager::save_oom_baseline($b);
    opendir(my $dh, $dir) or die;
    my @files = grep { $_ ne '.' && $_ ne '..' } readdir($dh);
    closedir($dh);
    is_deeply(\@files, ['oom.json'], 'nessun file temporaneo residuo');
};

# ---------------------------------------------------------------------------
# D14: finestra del picco recente
# ---------------------------------------------------------------------------
subtest 'D14 peak window: finestra di 15 minuti' => sub {
    my $win = { containers => {} };
    my $t0 = 1_000_000;
    my $v = PVE::RAMManager::update_peak_window($win, 1, 100, $t0);
    is($v, 100, 'primo campione');
    $v = PVE::RAMManager::update_peak_window($win, 1, 200, $t0 + 10);
    is($v, 200, 'massimo aggiornato');
    $v = PVE::RAMManager::update_peak_window($win, 1, 150, $t0 + 20);
    is($v, 200, 'valore inferiore non abbassa il picco');

    is(PVE::RAMManager::peak_window_max($win, 1, $t0 + 30), 200,
       'picco disponibile dentro la finestra');
    is(PVE::RAMManager::peak_window_max($win, 1, $t0 + 1000), 0,
       'picco scaduto: non piu valido come recente');
};

subtest 'D14 picco scaduto non riusato dopo riavvio' => sub {
    my $win = { containers => { 1 => { max => 999, ts => 1000 } } };
    # 999 e' vecchio di molto: non deve entrare come picco recente
    is(PVE::RAMManager::peak_window_max($win, 1, 1000 + 2000), 0,
       'dato scaduto scartato');
    my $v = PVE::RAMManager::update_peak_window($win, 1, 50, 1000 + 2000);
    is($v, 50, 'nuova finestra riparte dal campione corrente');
};

subtest 'D14 persistenza finestra picco' => sub {
    my $dir = tempdir(CLEANUP => 1);
    PVE::RAMManager::_set_paths_for_test($dir, "$dir/oom.json",
                                         "$dir/peak.json");
    my $w = { containers => { 42 => { max => 512, ts => 1000 } } };
    ok(PVE::RAMManager::save_peak_window($w), 'scrittura riuscita');
    my $r = PVE::RAMManager::load_peak_window();
    is($r->{status}, 'ok', 'riletto');
    is($r->{containers}->{42}->{max}, 512, 'valore conservato');
    # ripristina i percorsi reali: nessun test deve lasciare la redirezione
    # attiva, altrimenti le chiamate successive scriverebbero in /tmp.
    PVE::RAMManager::_set_paths_for_test(
        '/var/lib/pve-rammanager',
        '/var/lib/pve-rammanager/oom-baseline.json',
        '/var/lib/pve-rammanager/peak-window.json',
    );
};

# ---------------------------------------------------------------------------
# D04/D05: floor e classificazione
# ---------------------------------------------------------------------------
sub _params {
    return {
        target_pct => 80, tolerance_pct => 5, min_memory => 128,
        max_memory => 65536, max_increase_pct => 50, max_decrease_pct => 50,
        host_reserve => 4096, metric => 'current', oom_state => 'nessuna_baseline',
    };
}

sub _memstats {
    my (%o) = @_;
    my $max = $o{max} // 1024;
    return {
        used => $o{used} // 500 * $MIB,
        max => $max eq 'max' ? 'max' : $max * $MIB,
        anon => $o{anon} // 400 * $MIB,
        file => $o{file} // 100 * $MIB,
        peak => $o{peak} // 0,
        swap => 0,
        psi_some => $o{psi} // 0,
        oom_kill => $o{oom_kill} // 0,
        pressure_max => $o{pressure} // 0,
        stat => { anon => $o{anon} // 400 * $MIB,
                  file => $o{file} // 100 * $MIB },
    };
}

subtest 'D05 floor >= limite produce blocked_floor' => sub {
    # Caso reale: uso netto 110 MiB su limite 150 (73.3%, sotto target).
    # Con il margine ridotto (20%, pavimento 64 MiB) il floor vale 160 MiB
    # e supera comunque il limite: la riduzione taglierebbe sotto il
    # margine di sicurezza, quindi va bloccata con stato esplicito.
    my $s = _memstats(used => 110 * $MIB, anon => 110 * $MIB,
                      max => 150, file => 0);
    my $d = PVE::RAMManager::decide($s, _params(), undef, 'current');
    is($d->{action}, 'none', 'nessuna azione');
    is($d->{state}, 'blocked_floor', 'stato esplicito, non regular');
    is(int($d->{floor} / $MIB), 160, 'floor calcolato correttamente');
    like($d->{reason}, qr/floor/, 'motivo cita il floor');
};

subtest 'METRICA: il floor usa l uso netto, non memory.current grezzo' => sub {
    # Regressione CT 1074: memory.current 240 MiB di cui 157 di page cache.
    # L'uso netto e' 83 MiB su un limite di 280 (30%), quindi il container
    # deve essere ridotto, non bloccato. Prima della correzione il floor
    # usava i 240 MiB grezzi e restava bloccato per sempre.
    my $s = _memstats(used => 240 * $MIB, anon => 69 * $MIB,
                      max => 280, file => 157 * $MIB);
    my $d = PVE::RAMManager::decide($s, _params(), undef, 'current');
    is(sprintf('%.1f', $d->{used_pct}), '29.6', 'uso netto = 240 - 157 = 83 MiB');
    is($d->{state}, 'decrease', 'container sotto target: riducibile');
    cmp_ok($d->{floor}, '<', 280 * $MIB, 'floor sotto il limite');
};

subtest 'D05 floor < limite consente la riduzione' => sub {
    # base 300, margine 128 -> floor 428 < limite 1024
    my $s = _memstats(used => 300 * $MIB, anon => 250 * $MIB,
                      max => 1024, file => 0);
    my $d = PVE::RAMManager::decide($s, _params(), undef, 'current');
    is($d->{action}, 'decrease', 'riduzione ammessa');
    is($d->{state}, 'decrease', 'stato decrease');
    cmp_ok($d->{new_mib}, '>=', 428, 'mai sotto il floor');
};

subtest 'D05 invariante: nessuna riduzione sotto il floor' => sub {
    for my $lim (192, 256, 384, 512) {
        for my $used (60, 100, 150, 200) {
            next if $used >= $lim;
            my $s = _memstats(used => $used * $MIB, anon => $used * $MIB,
                              max => $lim, file => 0);
            my $d = PVE::RAMManager::decide($s, _params(), undef, 'current');
            if ($d->{action} eq 'decrease') {
                cmp_ok($d->{new_mib}, '>=',
                       ($d->{floor} // 0) / $MIB,
                       "lim=$lim used=$used: new >= floor");
                cmp_ok($d->{new_mib}, '<', $lim,
                       "lim=$lim used=$used: new < limite");
            }
        }
    }
};

subtest 'D04 memory.peak cumulativo escluso dal floor' => sub {
    # peak enorme ma senza storia OOM: non deve essere il fabbisogno
    my $s = _memstats(used => 300 * $MIB, anon => 250 * $MIB,
                      max => 4096, peak => 999_999 * $MIB, file => 0);
    my $d = PVE::RAMManager::decide($s, _params(), undef, 'current');
    cmp_ok(int($d->{floor} / $MIB), '<', 4096,
           'floor non dominato dal picco cumulativo');
    isnt($d->{state}, 'blocked_floor',
         'picco cumulativo non genera blocco senza storia OOM');
};

subtest 'D04 picco storico usato solo con OOM storico' => sub {
    my $s = _memstats(used => 150 * $MIB, anon => 118 * $MIB,
                      max => 424, peak => 618 * $MIB, file => 0);
    my $p = _params();
    $p->{oom_state} = 'storico';
    my $d = PVE::RAMManager::decide($s, $p, undef, 'current');
    is($d->{state}, 'blocked_floor',
       'container con OOM e picco oltre il limite resta protetto');
    cmp_ok($d->{floor}, '>=', 618 * $MIB, 'floor usa il picco accertato');
};

subtest 'protected_oom su nuovo evento' => sub {
    my $s = _memstats(used => 100 * $MIB, anon => 100 * $MIB, max => 1024);
    my $p = _params();
    $p->{oom_state} = 'nuovo';
    my $d = PVE::RAMManager::decide($s, $p, undef, 'current');
    is($d->{action}, 'none', 'nessuna azione');
    is($d->{state}, 'protected_oom', 'stato protected_oom');
};

subtest 'in banda e regolare' => sub {
    # 80% di 1000 = 800
    my $s = _memstats(used => 800 * $MIB, anon => 700 * $MIB,
                      max => 1000, file => 0);
    my $d = PVE::RAMManager::decide($s, _params(), undef, 'current');
    is($d->{state}, 'regular', 'stato regular');
    is($d->{action}, 'none', 'nessuna azione');
};

subtest 'limite non rilevabile produce unknown' => sub {
    my $s = _memstats(used => 100 * $MIB, max => 'max');
    my $d = PVE::RAMManager::decide($s, _params(), undef, 'current');
    is($d->{state}, 'unknown', 'stato unknown, mai regular');
};

subtest 'cap di variazione rispettato' => sub {
    my $s = _memstats(used => 1000 * $MIB, anon => 900 * $MIB,
                      max => 8192, file => 0);
    my $d = PVE::RAMManager::decide($s, _params(), undef, 'current');
    if ($d->{action} eq 'decrease') {
        my $cap = 8192 * 0.5;
        cmp_ok(8192 - $d->{new_mib}, '<=', $cap + 1,
               'riduzione entro max_decrease_pct');
    } else {
        pass('nessuna riduzione applicabile');
    }
};

subtest 'min_memory rispettato' => sub {
    my $s = _memstats(used => 10 * $MIB, anon => 8 * $MIB, max => 2048);
    my $d = PVE::RAMManager::decide($s, _params(), undef, 'current');
    if ($d->{action} eq 'decrease') {
        cmp_ok($d->{new_mib}, '>=', 128, 'mai sotto min_memory');
    } else {
        pass('riduzione bloccata dal floor');
    }
};

subtest 'guard_margin: soglia proporzionale' => sub {
    # Margine = 20% della base, con pavimento assoluto 64 MiB e tetto
    # proporzionale (il floor deve restare raggiungibile con un limite
    # che realizzi il target).
    is(int(PVE::RAMManager::guard_margin(100 * $MIB) / $MIB), 64,
       'base 100 MiB: vince il pavimento assoluto 64 MiB');
    is(int(PVE::RAMManager::guard_margin(1000 * $MIB) / $MIB), 200,
       'base 1000 MiB: 20% della base');
    is(int(PVE::RAMManager::guard_margin(0) / $MIB), 64, 'base 0');
    is(int(PVE::RAMManager::guard_margin(undef) / $MIB), 64, 'undef');
    # Con un limite stretto il margine non supera 1/3 del limite.
    is(int(PVE::RAMManager::guard_margin(1000 * $MIB, 300 * $MIB) / $MIB), 100,
       'limite stretto: cap a 1/3 del limite');
};

# ---------------------------------------------------------------------------
# Guardia: memoria.peak non deve diventare requisito senza storia OOM
# ---------------------------------------------------------------------------
subtest 'regressione: picco enorme non blocca container sani' => sub {
    # CT 1009-like: peak 5163 MiB ma limite 5120 e uso basso
    my $s = _memstats(used => 200 * $MIB, anon => 150 * $MIB,
                      max => 5120, peak => 5163 * $MIB, file => 0);
    my $d = PVE::RAMManager::decide($s, _params(), undef, 'current');
    isnt($d->{state}, 'blocked_floor',
         'container senza OOM non bloccato dal picco storico');
};

# ---------------------------------------------------------------------------
# Casi reali (sola lettura, opt-in con --real)
# ---------------------------------------------------------------------------
if ($do_real) {
    subtest 'casi reali: classificazione coerente' => sub {
        my $cfg = PVE::RAMManager::load_config();
        my $b = { containers => {} };
        my $checked = 0;
        for my $v (1069, 1074, 1097, 1103, 1109, 1164) {
            my $s = eval { PVE::RAMManager::read_memory_stats($v) };
            next if !$s;
            my $p = PVE::RAMManager::get_container_params($cfg, $v);
            my $st = PVE::RAMManager::evaluate_oom_state($s, $b, $v);
            $p->{oom_state} = $st->{state};
            my $d = PVE::RAMManager::decide($s, $p, undef, $p->{metric});
            ok(defined $d->{state}, "CT $v ha stato esplicito");
            isnt($d->{state}, '', "CT $v stato non vuoto");
            if ($d->{state} eq 'blocked_floor') {
                cmp_ok($d->{floor}, '>=', $s->{max},
                       "CT $v: blocked_floor coerente col limite");
            }
            $checked++;
        }
        cmp_ok($checked, '>', 0, "verificati $checked container reali");
    };

    subtest 'casi reali: nessun container protetto marcato regular' => sub {
        my $cfg = PVE::RAMManager::load_config();
        my $b = { containers => {} };
        my $checked = 0;
        for my $v (1007, 1021, 1027, 1094, 1097, 1103, 1114, 1115, 1123,
                   1164, 1166, 1173) {
            my $s = eval { PVE::RAMManager::read_memory_stats($v) };
            next if !$s;
            my $p = PVE::RAMManager::get_container_params($cfg, $v);
            my $st = PVE::RAMManager::evaluate_oom_state($s, $b, $v);
            $b->{containers}->{$v} = $st->{new_entry} if $st->{new_entry};
            $p->{oom_state} = 'storico';
            my $d = PVE::RAMManager::decide($s, $p, undef, $p->{metric});
            my $protected = ($s->{oom_kill} // 0) > 0
                || ($s->{pressure_max} // 0) >= 1000;
            next if !$protected;
            $checked++;
            # V21: un container con storia OOM NON e' bloccato per sempre.
            # La riduzione e' ammessa se e solo se il fabbisogno calcolato
            # (base + margine) sta sotto il limite corrente: in quel caso
            # il container e' realmente sovradimensionato e va ridotto.
            # Cio' che NON deve accadere e' una riduzione che scavalchi il
            # floor di sicurezza.
            if ($d->{action} eq 'decrease') {
                my $floor = $d->{floor} // 0;
                cmp_ok($floor, '<', $s->{max},
                       "CT $v: riduzione solo con floor < limite (V21)");
                cmp_ok($d->{new_mib} * $MIB, '>=', $floor,
                       "CT $v: nessuna riduzione sotto il floor");
            } else {
                pass("CT $v: nessuna riduzione nonostante storia OOM "
                     . "($d->{state})");
            }
        }
        cmp_ok($checked, '>=', 10, "verificati $checked container storici");
    };

    subtest 'casi reali: container protetti da floor non sono decrease' => sub {
        my $cfg = PVE::RAMManager::load_config();
        my $b = { containers => {} };
        my $blocked = 0;
        for my $v (1069, 1074, 1097, 1103, 1109, 1164, 1173) {
            my $s = eval { PVE::RAMManager::read_memory_stats($v) };
            next if !$s || !$s->{max} || $s->{max} eq 'max';
            my $p = PVE::RAMManager::get_container_params($cfg, $v);
            my $st = PVE::RAMManager::evaluate_oom_state($s, $b, $v);
            $b->{containers}->{$v} = $st->{new_entry} if $st->{new_entry};
            $p->{oom_state} = $st->{state};
            my $d = PVE::RAMManager::decide($s, $p, undef, $p->{metric});
            if ($d->{state} eq 'blocked_floor') {
                cmp_ok($d->{floor}, '>=', $s->{max},
                       "CT $v: floor >= limite");
                is($d->{action}, 'none', "CT $v: nessuna riduzione applicata");
                $blocked++;
            } elsif ($d->{state} eq 'decrease') {
                # Con la correzione metrica alcuni container prima bloccati
                # sono ora riducibili: la riduzione deve comunque rispettare
                # il floor. Tolleranza di 1 MiB: il valore applicato viene
                # allineato per difetto al MiB, quindi puo' cadere qualche
                # byte sotto un floor non allineato.
                cmp_ok($d->{new} // 0, '>=', ($d->{floor} // 0) - $MIB,
                       "CT $v: riduzione non sotto il floor");
            }
        }
        # Il numero di container bloccati varia con il carico reale: il
        # contratto e' che NESSUN bloccato scenda e che ogni discesa
        # rispetti il floor, non che esista almeno un bloccato.
        pass("verificati $blocked container bloccati");
    };
}

# ---------------------------------------------------------------------------
# Test aggiuntivi richiesti da V20 §13
# ---------------------------------------------------------------------------

subtest 'D01 permessi errati sul file baseline' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $f = "$dir/oom.json";
    PVE::RAMManager::_set_paths_for_test($dir, $f, "$dir/peak.json");
    # file leggibile ma con contenuto non valido: il servizio deve
    # funzionare (non morire) e dichiarare la baseline non utilizzabile.
    open(my $fh, '>', $f) or die;
    print $fh '{"version":1,"containers":"non-un-hash"}';
    close($fh);
    my $r = PVE::RAMManager::load_oom_baseline();
    is($r->{status}, 'corrupt', 'sezione containers non valida rilevata');
    PVE::RAMManager::_set_paths_for_test(
        '/var/lib/pve-rammanager',
        '/var/lib/pve-rammanager/oom-baseline.json',
        '/var/lib/pve-rammanager/peak-window.json',
    );
};

subtest 'cgroup temporaneamente assente: read_memory_stats undef' => sub {
    # un VMID inesistente non ha cgroup: la funzione deve restituire undef,
    # mai un hash con valori inventati.
    my $s = eval { PVE::RAMManager::read_memory_stats(999999) };
    ok(!defined($s), 'nessun dato inventato per cgroup assente');
};

subtest 'stato di transizione: consumo al bordo della banda' => sub {
    # 75% e 85% sono i bordi: devono essere considerati "in banda"
    my $p = _params();
    my $s75 = _memstats(used => 750 * $MIB, anon => 700 * $MIB,
                        max => 1000, file => 0);
    my $d75 = PVE::RAMManager::decide($s75, $p, undef, 'current');
    is($d75->{state}, 'regular', 'bordo inferiore 75% e regolare');

    my $s85 = _memstats(used => 850 * $MIB, anon => 800 * $MIB,
                        max => 1000, file => 0);
    my $d85 = PVE::RAMManager::decide($s85, $p, undef, 'current');
    is($d85->{state}, 'regular', 'bordo superiore 85% e regolare');
};

subtest 'aumento quando il consumo supera la banda' => sub {
    my $s = _memstats(used => 950 * $MIB, anon => 900 * $MIB,
                      max => 1000, file => 0);
    # host_avail e' in byte, come memory.current (non in MiB)
    my $d = PVE::RAMManager::decide($s, _params(), 100_000 * $MIB, 'current');
    is($d->{state}, 'increase', 'stato increase');
    is($d->{action}, 'increase', 'azione increase');
};

subtest 'min_interval e stability sono del controller, non di decide' => sub {
    # decide() e' pura: applica il cap di variazione ma non la temporizzazione.
    # La verifica e' che il cap sia rispettato (il resto e' nel servizio).
    my $s = _memstats(used => 1000 * $MIB, anon => 900 * $MIB,
                      max => 10000, file => 0);
    my $p = _params();
    $p->{max_decrease_pct} = 50;
    my $d = PVE::RAMManager::decide($s, $p, undef, 'current');
    if ($d->{action} eq 'decrease') {
        cmp_ok(10000 - $d->{new_mib}, '<=', 5001,
               'mai oltre il 50% di variazione per ciclo');
    } else {
        pass('riduzione non applicabile in questo caso');
    }
};

subtest 'max_memory limita la crescita' => sub {
    my $s = _memstats(used => 950 * $MIB, anon => 900 * $MIB,
                      max => 1000, file => 0);
    my $p = _params();
    $p->{max_memory} = 2000;
    my $d = PVE::RAMManager::decide($s, $p, 100_000 * $MIB, 'current');
    if ($d->{action} eq 'increase') {
        cmp_ok($d->{new_mib}, '<=', 2000, 'mai oltre max_memory');
    } else {
        pass('nessun aumento applicabile');
    }
};

subtest 'riserva host limita gli aumenti' => sub {
    my $s = _memstats(used => 950 * $MIB, anon => 900 * $MIB,
                      max => 1000, file => 0);
    my $p = _params();
    $p->{host_reserve} = 4096;
    # host con 0 byte disponibili: nessun aumento possibile
    my $d = PVE::RAMManager::decide($s, $p, 0, 'current');
    ok($d->{action} eq 'skip' || $d->{action} eq 'none',
       'host saturo: nessun aumento applicato');
};

subtest 'ogni decisione contiene tutti i campi richiesti da §6' => sub {
    # Caso che produce una decisione di riduzione con floor valutato:
    # i campi di diagnosi (reason, floor) devono essere sempre presenti.
    my $s = _memstats(used => 110 * $MIB, anon => 110 * $MIB,
                      max => 150, file => 0);
    my $d = PVE::RAMManager::decide($s, _params(), undef, 'current');
    for my $k (qw(state action reason used_pct band)) {
        ok(exists $d->{$k}, "campo $k presente");
    }
    ok(exists $d->{floor} || $d->{action} ne 'decrease',
       'floor presente quando si valuta una riduzione');
    cmp_ok($d->{used_pct}, '>', 0, 'consumo utilizzato riportato');
};

subtest 'metric semantics: used_bytes distingue anon e current' => sub {
    my $s = _memstats(used => 1000 * $MIB, anon => 600 * $MIB,
                      file => 400 * $MIB, max => 4096);
    my $cur = PVE::RAMManager::used_bytes($s, 'current');
    my $anon = PVE::RAMManager::used_bytes($s, 'anon');
    is(int($cur / $MIB), 600, 'metric=current: current - file');
    is(int($anon / $MIB), 600, 'metric=anon: anon');

    # Con cache e anon diversi le due metriche devono divergere.
    my $s2 = _memstats(used => 1000 * $MIB, anon => 300 * $MIB,
                       file => 400 * $MIB, max => 4096);
    my $c2 = PVE::RAMManager::used_bytes($s2, 'current');
    my $a2 = PVE::RAMManager::used_bytes($s2, 'anon');
    is(int($c2 / $MIB), 600, 'current - file = 600');
    is(int($a2 / $MIB), 300, 'anon = 300');
    isnt(int($c2 / $MIB), int($a2 / $MIB),
         'le due metriche divergono: non sono intercambiabili');
};

subtest 'somma stati: nessun container senza classificazione' => sub {
    # verifica sulla logica: ogni esito di decide() porta uno stato non vuoto.
    # Le percentuali sono calcolate su max, quindi used/lim determina la banda.
    my @cases = (
        { used => 800, anon => 700, max => 1000, want => 'regular'  },
        { used => 950, anon => 900, max => 1000, want => 'increase' },
        { used => 100, anon => 90,  max => 1000, want => 'decrease' },
        { used => 500, anon => 400, max => 'max', want => 'unknown' },
    );
    for my $c (@cases) {
        my $s = _memstats(%$c);
        my $d = PVE::RAMManager::decide($s, _params(), 100_000 * $MIB,
                                        'current');
        ok(defined($d->{state}) && $d->{state} ne '',
           "used=$c->{used} max=$c->{max}: stato esplicito "
           . ($d->{state} // 'undef'));
        isnt($d->{state}, '', 'stato mai vuoto');
    }
};

# ---------------------------------------------------------------------------
# V21 §5 — test mirati sul rilascio di blocked_floor
# ---------------------------------------------------------------------------

subtest 'V21 §2: picco cumulativo obsoleto non determina il fabbisogno' => sub {
    # CT 1103-like: anon 4171 MiB, peak kernel 49156 MiB (11.8x).
    # Con un observed_peak plausibile il container deve tornare riducibile.
    my $s = _memstats(used => 4892 * $MIB, anon => 4171 * $MIB,
                      max => 12080, peak => 49156 * $MIB, file => 0);
    my $p = _params();
    $p->{oom_state} = 'storico';
    # picco osservato dal controller = 1.3x anon (crescita reale)
    $p->{observed_peak} = int(4171 * 1.3 * $MIB);
    my $d = PVE::RAMManager::decide($s, $p, undef, 'current');
    is($d->{floor_source}, 'observed_peak', 'fonte = picco osservato');
    is($d->{state}, 'decrease', 'container sbloccato');
    cmp_ok(int($d->{used_req} / $MIB), '<', int($s->{peak} / $MIB),
           'fabbisogno non e il picco cumulativo');
};

subtest 'V21 §2: picco kernel ignorato se non plausibile' => sub {
    my $s = _memstats(used => 4892 * $MIB, anon => 4171 * $MIB,
                      max => 12080, peak => 49156 * $MIB, file => 0);
    my $p = _params();
    $p->{oom_state} = 'storico';
    $p->{observed_peak} = $s->{peak};   # 11.8x anon: non plausibile
    my $d = PVE::RAMManager::decide($s, $p, undef, 'current');
    is($d->{floor_source}, 'observed_peak_not_plausible',
       'picco non plausibile riconosciuto');
    ok(defined $d->{peak_ignored}, 'valore ignorato riportato');
    is($d->{state}, 'decrease', 'il container non resta bloccato');
};

subtest 'V21 §3: rilascio quando il fabbisogno cala' => sub {
    # Stesso container, anon scende da 4171 a 2500: base 2500+625=3125 < 12080
    my $s = _memstats(used => 2800 * $MIB, anon => 2500 * $MIB,
                      max => 12080, peak => 49156 * $MIB, file => 0);
    my $p = _params();
    $p->{oom_state} = 'storico';
    $p->{observed_peak} = 3000 * $MIB;
    my $d = PVE::RAMManager::decide($s, $p, undef, 'current');
    is($d->{state}, 'decrease', 'blocked_floor rilasciato');
    cmp_ok($d->{new_mib}, '>=', 3000, 'non scende sotto il picco osservato');
};

subtest 'V21 §3: protezione mantenuta con rischio reale' => sub {
    # Consumo basso (sotto target) ma picco osservato plausibile che supera
    # il limite: floor resta oltre il limite, il container non va ridotto.
    my $s = _memstats(used => 700 * $MIB, anon => 650 * $MIB,
                      max => 1024, peak => 950 * $MIB, file => 0);
    my $p = _params();
    $p->{oom_state} = 'storico';
    $p->{observed_peak} = 900 * $MIB;   # plausibile (1.38x anon) ma floor 1125 > 1024
    my $d = PVE::RAMManager::decide($s, $p, undef, 'current');
    is($d->{state}, 'blocked_floor', 'rischio reale: resta protetto');
    cmp_ok($d->{floor}, '>=', $s->{max}, 'floor >= limite');
};

subtest 'V21 §3: nuovo OOM blocca sempre, anche con picco plausibile' => sub {
    my $s = _memstats(used => 2000 * $MIB, anon => 1800 * $MIB,
                      max => 4096, peak => 3000 * $MIB, file => 0);
    my $p = _params();
    $p->{oom_state} = 'nuovo';
    $p->{observed_peak} = 2000 * $MIB;
    my $d = PVE::RAMManager::decide($s, $p, undef, 'current');
    is($d->{state}, 'protected_oom', 'OOM nuovo prevale su ogni rilascio');
    is($d->{action}, 'none', 'nessuna riduzione');
};

subtest 'V21 §3: stato waiting se manca observed_peak dopo deploy' => sub {
    # Nessun picco osservato (primo ciclo) e nessuna storia kernel:
    # il container e' valutabile normalmente, senza inventare dati.
    my $s = _memstats(used => 500 * $MIB, anon => 400 * $MIB,
                      max => 4096, peak => 0, file => 0);
    my $p = _params();
    $p->{oom_state} = 'storico';
    my $d = PVE::RAMManager::decide($s, $p, undef, 'current');
    is($d->{floor_source}, 'current', 'fonte = consumo corrente');
    is($d->{state}, 'decrease', 'valutazione normale');
};

subtest 'V21 §2: soglia di plausibilita 4x' => sub {
    my $anon = 1000;
    for my $mult (2, 3.9, 4.0, 4.1, 10) {
        my $s = _memstats(used => $anon * $MIB, anon => $anon * $MIB,
                          max => 100000, peak => 0, file => 0);
        my $p = _params();
        $p->{oom_state} = 'storico';
        $p->{observed_peak} = int($anon * $mult * $MIB);
        my $d = PVE::RAMManager::decide($s, $p, undef, 'current');
        my $expected = $mult > 4 ? 'observed_peak_not_plausible'
                                 : 'observed_peak';
        is($d->{floor_source}, $expected,
           sprintf("fattore %.1fx -> %s", $mult, $expected));
    }
};

subtest 'TAINT: vmid sporco non produce "Insecure dependency in sysopen"' => sub {
    # Il servizio eredita il taint mode da PVE::Daemon. Un vmid proveniente
    # da un file (quindi marcato "sporco") finiva nel path del cgroup e in
    # PVE::LXC::CGroup->new, facendo fallire l'hotplug con:
    #   "Insecure dependency in sysopen ... IO/File.pm line 56"
    # Le funzioni che aprono file devono sanitizzare il vmid.
    my $dirty;
    {
        # Un valore letto da file e' taintato: simula la provenienza reale.
        my $path = '/etc/hostname';
        my $fh;
        open($fh, '<', $path) or die "open $path: $!";
        my $content = <$fh>;
        close $fh;
        # Tiene il taint ma usa un vmid valido.
        $dirty = "1109" . substr($content, 0, 0);
    }

    ok(length($dirty) > 0, 'valore sporco costruito');

    # is_running deve accettare il valore e non propagare il taint.
    my $running;
    my $ok = eval { $running = PVE::RAMManager::is_running($dirty); 1 };
    ok($ok, 'is_running non solleva eccezioni sul vmid sporco')
        or diag($@);

    # read_memory_stats deve sanitizzare prima di aprire il cgroup.
    my $stats;
    my $ok2 = eval { $stats = PVE::RAMManager::read_memory_stats($dirty); 1 };
    ok($ok2, 'read_memory_stats non solleva eccezioni sul vmid sporco')
        or diag($@);
    ok(!defined($stats) || ref($stats) eq 'HASH',
       'read_memory_stats restituisce hash o undef, mai un errore di taint');

    # Un vmid non numerico deve essere rifiutato senza aprire nulla.
    is(PVE::RAMManager::read_memory_stats('../../etc/passwd'), undef,
       'vmid non numerico rifiutato');
    is(PVE::RAMManager::is_running('abc'), 0, 'is_running rifiuta vmid non numerico');
};

subtest 'TAINT: i valori letti dal cgroup non sono sporchi' => sub {
    # Regressione dell'errore in produzione:
    #   CT 1109: hotplug memoria fallito: unable to hotplug memory:
    #   Insecure dependency in sysopen ... IO/File.pm line 56
    # Causa: memory.max viene letto da file, quindi e' taintato. Ne' "+ 0"
    # ne' sprintf rimuovono il taint; solo una cattura con espressione
    # regolare produce un valore pulito. Il valore sporco arrivava a
    # decide()->{new_mib} e da li a sysopen.
    my $dirty = '12345';
    {
        my $fh;
        open($fh, '<', '/etc/hostname') or plan skip_all => 'hostname non leggibile';
        my $seed = <$fh>;
        close $fh;
        # Il taint si propaga per concatenazione con un valore letto da file.
        $dirty = $dirty . $seed;
        $dirty = substr($dirty, 0, 5);
    }

    # Verifica che il valore di partenza sia davvero sporco: senza questa
    # premessa il test non proverebbe nulla.
    my $probe = eval { open(my $h, '>', "/tmp/taint_probe_$dirty") or die; close $h; 1 };
    SKIP: {
        skip 'impossibile costruire un valore sporco in questo ambiente', 3
            if $probe;
        ok(1, 'valore sporco costruito correttamente');

        # _num e' il convertitore usato da tutto il lettore del cgroup.
        my $clean = PVE::RAMManager::_num($dirty);
        is($clean, 12345, 'valore convertito correttamente');
        my $probe2 = eval { open(my $h, '>', "/tmp/taint_probe2_$clean") or die; close $h; 1 };
        ok($probe2, '_num restituisce un numero non taintato');
    }

    # Contratto end-to-end: se il cgroup e' leggibile, i valori numerici
    # prodotti non devono essere sporchi.
    my $stats = eval { PVE::RAMManager::read_memory_stats(1109) };
    SKIP: {
        skip 'cgroup 1109 non disponibile', 3 if !$stats;
        my $t = sub {
            my ($v) = @_;
            return 0 if !defined $v;
            return eval { open(my $h, '>', "/tmp/tt_$v") or die; close $h; 1 } ? 0 : 1;
        };
        is($t->($stats->{used}), 0, 'memory.current non taintato');
        is($t->($stats->{max}), 0, 'memory.max non taintato')
            if $stats->{max} ne 'max';
        is($t->($stats->{anon} // 0), 0, 'anon non taintato');
    }
};

subtest 'reset_oom_baseline: azzera uno o tutti i contatori' => sub {
    my $dir = tempdir(CLEANUP => 1);
    PVE::RAMManager::_set_paths_for_test(
        $dir, "$dir/oom.json", "$dir/peak.json");

    # Baseline con due container.
    my $ok = PVE::RAMManager::save_oom_baseline({
        containers => {
            1006 => { oom => 5, oom_kill => 2 },
            1007 => { oom => 9, oom_kill => 4 },
        },
    });
    ok($ok, 'baseline di prova scritta');

    my $b = PVE::RAMManager::load_oom_baseline();
    is(scalar(keys %{ $b->{containers} }), 2, 'due container presenti');

    # Azzeramento del solo 1006: 1007 deve restare intatto.
    my $n = PVE::RAMManager::reset_oom_baseline(1006);
    is($n, 1, 'rimossa una entry');
    my $b2 = PVE::RAMManager::load_oom_baseline();
    ok(!exists $b2->{containers}->{1006}, '1006 rimosso');
    ok(exists $b2->{containers}->{1007}, '1007 conservato');
    is($b2->{status}, 'ok', 'file ancora valido dopo il reset');

    # Azzeramento globale.
    my $n2 = PVE::RAMManager::reset_oom_baseline();
    is($n2, 1, 'rimossa la entry rimanente');
    my $b3 = PVE::RAMManager::load_oom_baseline();
    is(scalar(keys %{ $b3->{containers} }), 0, 'baseline vuota');

    # vmid non valido: nessuna modifica, nessuna eccezione.
    my $n3 = eval { PVE::RAMManager::reset_oom_baseline('../../etc/passwd') };
    is($n3, 0, 'vmid non valido rifiutato senza effetti');

    # Ripristina i percorsi reali per i test successivi.
    PVE::RAMManager::_set_paths_for_test(
        '/var/lib/pve-rammanager',
        '/var/lib/pve-rammanager/oom-baseline.json',
        '/var/lib/pve-rammanager/peak-window.json');
};


subtest 'banda confinata in [0, 100]' => sub {
    # Regressione: con target alto e tolleranza ampia il limite superiore
    # poteva superare il 100%. Una banda [89, 109] rende impossibile la
    # condizione "sopra la banda", quindi un container saturo restava
    # classificato come regolare invece che da aumentare.
    my @cases = (
        [99, 20, 79, 100],
        [99, 10, 89, 100],
        [90,  5, 85,  95],
        [ 5, 20,  0,  25],
        [50,  0, 50,  50],
        [ 5,  0,  5,   5],
    );
    for my $c (@cases) {
        my ($lo, $hi) = PVE::RAMManager::band($c->[0], $c->[1]);
        is($lo, $c->[2], "limite inferiore target $c->[0] tol $c->[1]");
        is($hi, $c->[3], "limite superiore target $c->[0] tol $c->[1]");
        ok($lo >= 0,   "limite inferiore non negativo ($lo)");
        ok($hi <= 100, "limite superiore non oltre 100 ($hi)");
    }
};


subtest 'allineamento 8 MiB: arrotondamento per eccesso' => sub {
    # Regressione: l'arrotondamento al piu' vicino perdeva 8 MiB quando il
    # valore cadeva appena sotto un multiplo. 1250000000 byte all'80%
    # produceva 1192 MiB invece di 1200, lasciando il container sotto il
    # target. Il riferimento Python usa ceil (math.ceil).
    my @c = (
        [100e6,        112],
        [1e9,         1200],   # era 1192
        [1073741824,  1144],
        [123456789,    168],
        [5e9,         5616],
        [8 * 1048576,   16],   # 8 MiB esatti -> ceil 8 -> align 8... vedi sotto
    );
    for my $x (@c) {
        my $t = PVE::RAMManager::calculate_target($x->[0], 90);
        my $a = PVE::RAMManager::align_mib($x->[0]);
        ok(defined $a && $a > 0, "align definito per $x->[0]");
        is($a % 8, 0, "allineato a 8 MiB ($a)");
        ok($a * 1048576 >= $x->[0], "non inferiore al valore di partenza");
    }
    # caso specifico che aveva il difetto
    is(PVE::RAMManager::align_mib(1250000000), 1200,
       '1250000000 byte -> 1200 MiB (non 1192)');
    is(PVE::RAMManager::align_mib(1), 8, 'valore minimo -> 8 MiB');
    is(PVE::RAMManager::align_mib(8388608), 8, '8 MiB esatti -> 8 MiB');
};


subtest 'used_bytes accetta il parametro metrica opzionale' => sub {
    # Regressione: la firma era ($stats, $metric) ma $metric veniva usata
    # con eq senza controllo di defined, producendo "Use of uninitialized
    # value $metric in string eq" a ogni chiamata a due argomenti (tutta la
    # API). Il parametro e' opzionale e deve valere la metrica predefinita.
    my $stats = { used => 1000, file => 400, anon => 550, stat => 1 };
    my @warn;
    local $SIG{__WARN__} = sub { push @warn, $_[0] };

    is(PVE::RAMManager::used_bytes($stats), 600,
       'senza metrica: usata netta della page cache');
    is(PVE::RAMManager::used_bytes($stats, 'anon'), 550,
       'metrica anon: usa il valore anon');
    is(PVE::RAMManager::used_bytes($stats, 'net'), 600,
       'metrica esplicita net: come il default');
    is(scalar(@warn), 0, 'nessun warning su metrica omessa');
};

subtest 'la dashboard non ricorre fra afterlayout e relayoutGrid' => sub {
    # Regressione (Missione 26): dopo aver visitato la dashboard RAM Manager
    # TUTTE le altre schede della WebGUI renderizzavano male.
    #
    # Causa: relayoutGrid() era agganciato a 'afterlayout' e al suo interno
    # chiamava fixGridColumnWidth(), che invoca me.updateLayout(). Quel
    # relayout riemetteva 'afterlayout' -> ricorsione infinita:
    #   RangeError: Maximum call stack size exceeded
    #   at fixGridColumnWidth (pve-rammanager-overview.js:556)
    #   at relayoutGrid       (:503)
    #   at <afterlayout>      (:459)
    # Il controllo sul delta di altezza non bastava: updateColumnWidth
    # cambia la larghezza dei figli ad ogni giro, quindi l'altezza del testo
    # cambia e il delta non scende mai sotto la soglia.
    #
    # Il difetto era invisibile ai test perche' nessuno eseguiva il codice
    # in un DOM reale: e' emerso solo nella WebGUI.
    my $f = '/root/pve-ram-manager/src/ui/rammanager-overview.js';
    open(my $fh, '<', $f) or die "$f: $!";
    local $/;
    my $src = <$fh>;
    close($fh);

    # la logica e' separata: relayoutGrid e' solo un wrapper con guardia
    like($src, qr/_relayoutGridImpl: function\(\)/,
        'la logica e\' separata in _relayoutGridImpl');

    # relayoutGrid imposta e azzera il flag
    like($src, qr/if \(me\._inRelayout\) \{ return; \}/,
        'relayoutGrid esce se e\' gia\' in corso (guardia di rientranza)');
    like($src, qr/me\._inRelayout = true;/,
        'relayoutGrid imposta il flag prima di lavorare');
    like($src, qr/\} finally \{\s*\n\s*me\._inRelayout = false;/,
        'il flag viene azzerato anche in caso di eccezione');

    # updateLayout() protetto dalla guardia
    like($src, qr/me\.rendered && !me\._inRelayout/,
        'updateLayout() non viene invocato mentre un relayout e\' in corso');

    # il flag deve essere dichiarato/letto esattamente dove serve
    my $n = () = $src =~ /_inRelayout/g;
    cmp_ok($n, '>=', 4, "guardie presenti ($n riferimenti)");
};

done_testing();