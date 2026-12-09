#!/usr/bin/perl
# Calcoli del RAM Manager: target e banda devono restare nei limiti fisici.
#
# Difetti reali:
#
# 1) calculate_target con target_pct = -5 e used = 1000 restituiva -19999
#    byte, cioe' una memoria NEGATIVA che si propagava al calcolo del
#    target del container (e alla API2 che lo mostra). Con target_pct = 0
#    la divisione per zero era evitata solo perche' "!$target_pct" e' vero
#    anche per 0: il caso confine non era gestito in modo esplicito.
#    La funzione e' pubblica: API2::RAMManager la chiama con valori che non
#    passano da normalize_params(), dove il clamp e' l'unica difesa.
#
# 2) band con tolleranza negativa invertiva la banda: con target 75 e
#    tolleranza -10 si otteneva (85, 65), minimo MAGGIORE del massimo. Con
#    una banda invertita ogni confronto "sopra/sotto" risponde al contrario
#    e il controller aumenta la memoria quando dovrebbe ridurla.
use strict;
use warnings;
use Test::More;
use File::Spec;
use File::Basename qw(dirname);

my $root = dirname(dirname(File::Spec->rel2abs(__FILE__)));
my $lib  = File::Spec->catdir($root, 'src');
plan skip_all => "sorgenti non trovati in $lib" if !-d $lib;
unshift @INC, $lib;

require PVE::RAMManager;

# ===========================================================================
# 1. calculate_target: valori non validi non producono numeri assurdi
# ===========================================================================
{
    for my $pct (0, -1, -5, -100, 101, 200, 1e9) {
        my $r = PVE::RAMManager::calculate_target(1000, $pct);
        ok(!defined $r || ($r >= 0 && $r <= 1000),
            "calculate_target(1000, $pct) non produce un valore assurdo")
            or diag("ottenuto: " . (defined $r ? $r : 'undef'));
    }
    # Nessun valore negativo, qualunque sia l'input.
    for my $pct (-1000 .. 0) {
        my $r = PVE::RAMManager::calculate_target(1000, $pct);
        ok(!defined $r || $r >= 0, "target_pct $pct: nessun risultato negativo");
    }
}

# ===========================================================================
# 2. calculate_target: i casi legittimi restano corretti
# ===========================================================================
{
    is(PVE::RAMManager::calculate_target(1000, 75), 1333,
        'target 75% su 1000: 1333 (arrotondato)');
    is(PVE::RAMManager::calculate_target(1000, 100), 1000,
        'target 100%: nessun aumento oltre il misurato');
    is(PVE::RAMManager::calculate_target(1000, 50), 2000,
        'target 50%: raddoppia');
    ok(!defined PVE::RAMManager::calculate_target(0, 75),
        'used 0: nessun target');
    ok(!defined PVE::RAMManager::calculate_target(1000, undef),
        'target assente: nessun target');
}

# ===========================================================================
# 3. band: minimo sempre <= massimo
# ===========================================================================
{
    for my $target (0, 25, 50, 75, 99, 100, -5, 101) {
        for my $tol (0, 5, 20, 200, -5, -10, -200) {
            my ($lo, $hi) = PVE::RAMManager::band($target, $tol);
            cmp_ok($lo, '<=', $hi,
                "band($target, $tol): minimo <= massimo") or diag("$lo, $hi");
            cmp_ok($lo, '>=', 0, "band($target, $tol): minimo >= 0");
            cmp_ok($hi, '<=', 100, "band($target, $tol): massimo <= 100");
        }
    }
}

# ===========================================================================
# 4. band: casi attesi invariati
# ===========================================================================
{
    is_deeply([ PVE::RAMManager::band(75, 20) ], [ 55, 95 ],
        'band(75,20) = (55,95)');
    is_deeply([ PVE::RAMManager::band(99, 20) ], [ 79, 100 ],
        'band(99,20) = (79,100): il massimo resta confinato a 100');
    is_deeply([ PVE::RAMManager::band(5, 10) ], [ 0, 15 ],
        'band(5,10) = (0,15): il minimo resta confinato a 0');
    is_deeply([ PVE::RAMManager::band(100, 0) ], [ 100, 100 ],
        'band(100,0) = (100,100)');
    # Tolleranza negativa: banda simmetrica corretta, non invertita.
    is_deeply([ PVE::RAMManager::band(75, -10) ], [ 65, 85 ],
        'band(75,-10) = (65,85): tolleranza negativa non inverte la banda');
}

# ===========================================================================
# 5. align_mib: allineamento a 8 MiB, mai sotto 8
# ===========================================================================
{
    is(PVE::RAMManager::align_mib(0), 8, 'align_mib(0) = 8 (minimo)');
    is(PVE::RAMManager::align_mib(1), 8, 'align_mib(1) = 8');
    is(PVE::RAMManager::align_mib(8 * 1024 * 1024), 8, 'align_mib(8MiB) = 8');
    is(PVE::RAMManager::align_mib(9 * 1024 * 1024), 16,
        'align_mib(9MiB) = 16 (arrotonda per eccesso)');
    is(PVE::RAMManager::align_mib(1024 * 1024 * 1024 + 1), 1032,
        'align_mib(1GiB+1) = 1032');
    is(PVE::RAMManager::align_mib(1024 * 1024 * 1024), 1024,
        'align_mib(1GiB) = 1024 (gia\' allineato)');
}

done_testing();
