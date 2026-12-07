use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/../scripts";
use ParityOracle qw(resolve_oracle verify_oracle);
use File::Spec;
use File::Temp ();

# Cross-language parity: Perl renders must match the JS oracle byte-for-byte
# on a fast subset (the full 167-image-effect sweep lives in scripts/parity.pl).

use Math::Fractal::Noisemaker::PNG qw(decode_png encode_png);
use Math::Fractal::Noisemaker::Renderer qw(render_effect render_dsl);
use Math::Fractal::Noisemaker::Surface;

# The oracle resolves in the same order scripts/parity-summary uses:
# NOISEMAKER_CPU_DIR when it verifies, then a sibling checkout, then the
# exact scripts/oracle-lock.json revision installed in the provisioning
# cache root, verified against the recorded runtime digest. Without a
# provisioned oracle the parity cases skip.
# An explicitly configured NOISEMAKER_CPU_DIR must verify: a wrong or
# tampered oracle stops the run. Without any configured oracle the parity
# cases skip until the environment provisions the pinned runtime.
my $configured = defined $ENV{NOISEMAKER_CPU_DIR};
my $CPU_DIR = eval { resolve_oracle() };
if ($configured && !$CPU_DIR) {
    BAIL_OUT('Reference verification failed: ' . ($@ || 'unknown resolution error'));
}
plan skip_all => 'pinned noisemaker-for-cpu oracle could not be resolved and verified: '
    . ($@ || 'no pinned noisemaker-for-cpu available')
    unless $CPU_DIR;
my $CLI = File::Spec->catfile($CPU_DIR, 'bin', 'noisemaker-cpu.js');
my $PARITY_SCRIPT = File::Spec->catfile($FindBin::Bin, '..', 'scripts', 'parity.pl');

plan skip_all => 'JS oracle (node + noisemaker-cpu) not available'
    unless _quiet_system(undef, 'node', '--version') == 0;
pass('reference runtime matches the recorded oracle pin');

my $TMP = File::Temp::tempdir(CLEANUP => 1);

{
    local $ENV{NOISEMAKER_CPU_DIR} = File::Spec->catdir($TMP, 'missing-oracle');
    my $status = system($^X, $PARITY_SCRIPT, '--only', 'synth/solid');
    isnt($status, 0, 'parity harness fails when the JS oracle is unavailable');
}

my $unknown_status = system($^X, $PARITY_SCRIPT, '--only', 'not/an-effect');
isnt($unknown_status, 0, 'parity harness fails when no requested effect exists');

my $mixed_status = system($^X, $PARITY_SCRIPT, '--only', 'synth/solid,not/an-effect');
isnt($mixed_status, 0, 'parity harness fails when any requested effect is unknown');

sub _quiet_system {
    my ($input, @cmd) = @_;
    open my $saved_in,  '<&', \*STDIN  or die "cannot save STDIN: $!\n";
    open my $saved_out, '>&', \*STDOUT or die "cannot save STDOUT: $!\n";
    open my $saved_err, '>&', \*STDERR or die "cannot save STDERR: $!\n";
    my $status;
    my $ok = eval {
        if (defined $input) {
            open STDIN, '<', $input or die "cannot redirect STDIN: $!\n";
        }
        open STDOUT, '>', File::Spec->devnull or die "cannot redirect STDOUT: $!\n";
        open STDERR, '>', File::Spec->devnull or die "cannot redirect STDERR: $!\n";
        $status = system { $cmd[0] } @cmd;
        1;
    };
    my $error = $@;
    open STDIN,  '<&', $saved_in  or die "cannot restore STDIN: $!\n";
    open STDOUT, '>&', $saved_out or die "cannot restore STDOUT: $!\n";
    open STDERR, '>&', $saved_err or die "cannot restore STDERR: $!\n";
    die $error unless $ok;
    return $status;
}

sub js_effect {
    my ($effect_id, @extra) = @_;
    my $out = File::Spec->catfile($TMP, 'js.png');
    my @cmd = (
        'node', $CLI, 'effect', $effect_id,
        '--width', 8, '--height', 8, '--seed', 1, '--time', 0.25,
        '--output', $out, @extra,
    );
    _quiet_system(undef, @cmd) == 0 or die "oracle failed\n";
    open my $fh, '<:raw', $out or die $!;
    local $/;
    return decode_png(scalar <$fh>);
}

sub js_apply {
    my ($effect_id, $input, @extra) = @_;
    my $in  = File::Spec->catfile($TMP, 'input.png');
    my $out = File::Spec->catfile($TMP, 'js-apply.png');
    open my $input_fh, '>:raw', $in or die $!;
    print {$input_fh} encode_png($input);
    close $input_fh;
    my @cmd = (
        'node', $CLI, 'apply', $effect_id, $in,
        '--width', 8, '--height', 8, '--seed', 1, '--time', 0.25,
        '--output', $out, @extra,
    );
    _quiet_system(undef, @cmd) == 0 or die "oracle failed\n";
    open my $output_fh, '<:raw', $out or die $!;
    local $/;
    return decode_png(scalar <$output_fh>);
}

sub js_dsl {
    my ($source) = @_;
    my $in  = File::Spec->catfile($TMP, 'program.dsl');
    my $out = File::Spec->catfile($TMP, 'js-dsl.png');
    open my $program_fh, '>', $in or die $!;
    print {$program_fh} $source;
    close $program_fh;
    my @cmd = (
        'node', $CLI, 'render', '-',
        '--width', 8, '--height', 8, '--seed', 1, '--time', 0.25,
        '--output', $out,
    );
    _quiet_system($in, @cmd) == 0 or die "oracle failed\n";
    open my $output_fh, '<:raw', $out or die $!;
    local $/;
    return decode_png(scalar <$output_fh>);
}

sub max_diff {
    my ($a, $b) = @_;
    my @x = unpack 'C*', $a->to_rgba8;
    my @y = unpack 'C*', $b->to_rgba8;
    my $d = 0;
    for my $i (0 .. $#x) { my $v = abs($x[$i] - $y[$i]); $d = $v if $v > $d }
    return $d;
}

# generator with params
my $js = js_effect('synth/solid', '--param', 'color=#4080c0');
my $pl = render_effect('synth/solid', { color => '#4080c0' }, undef,
    width => 8, height => 8, seed => 1, time => 0.25);
is(max_diff($js, $pl), 0, 'synth/solid byte-exact');

$js = js_effect('synth/solid', '--param', 'color=[1,0,0,0.1]', '--param', 'alpha=0.6');
$pl = render_effect('synth/solid', { color => [1, 0, 0, 0.1], alpha => 0.6 }, undef,
    width => 8, height => 8, seed => 1, time => 0.25);
is(max_diff($js, $pl), 0, 'RGBA color retains the separate alpha parameter and matches CPU bytes');

# filter over the oracle's default solid
$js = js_effect('filter/invert');
my $solid = render_effect('synth/solid', {}, undef, width => 8, height => 8, seed => 1, time => 0.25);
$pl = render_effect('filter/invert', {}, { inputTex => $solid },
    width => 8, height => 8, seed => 1, time => 0.25);
is(max_diff($js, $pl), 0, 'filter/invert byte-exact');

# A varying input exercises octaveWarp's coordinate hash conversion; a solid
# input does not expose a warp difference.
my @pattern;
for my $y (0 .. 7) {
    for my $x (0 .. 7) {
        push @pattern, ($x * 32) / 255, ($y * 31) / 255,
            ((($x * 3 + $y * 5) % 8) * 29) / 255, 1;
    }
}
my $pattern = Math::Fractal::Noisemaker::Surface->new(8, 8, \@pattern);
$js = js_apply('filter/octaveWarp', $pattern,
    '--seed', '3', '--param', 'displacement=0.35', '--param', 'antialias=false');
$pl = render_effect('filter/octaveWarp', { seed => 3, displacement => 0.35, antialias => 0 },
    { inputTex => $pattern }, width => 8, height => 8, seed => 3, time => 0.25);
is(max_diff($js, $pl), 0, 'filter/octaveWarp varying-input warp is CPU byte-exact');

$js = js_apply('filter/degauss', $pattern,
    '--param', 'displacement=0.2');
$pl = render_effect('filter/degauss', { displacement => 0.2 },
    { inputTex => $pattern }, width => 8, height => 8, seed => 1, time => 0.25);
is(max_diff($js, $pl), 0, 'filter/degauss varying-input warp is CPU byte-exact');

# seeded generator (uint hash path)
$js = js_effect('synth/noise');
$pl = render_effect('synth/noise', {}, undef, width => 8, height => 8, seed => 1, time => 0.25);
is(max_diff($js, $pl), 0, 'synth/noise byte-exact');

# Stateful generator with an omitted nullable surface. The CPU runtime binds
# the canonical zero surface rather than inheriting a prior pass result.
$js = js_effect(
    'synth/navierStokes',
    '--param', 'iterationCount=1', '--param', 'iterations=4', '--param', 'zoom=1',
);
$pl = render_effect(
    'synth/navierStokes', { iterationCount => 1, iterations => 4, zoom => 1 }, {},
    width => 8, height => 8, seed => 1, time => 0.25,
);
cmp_ok(max_diff($js, $pl), '<=', 2, 'synth/navierStokes nullable input matches CPU');

# e86e1c6-era upstream semantics: for effects whose passes carry `repeat`
# (synth/navierStokes, synth/reactionDiffusion, synth3d/reactionDiffusion3d)
# the pass repeat IS the per-frame iteration count, so the group loop must not
# multiply it again — iterationCount 1 and 4 must render byte-identically
# (a requested 0 still bypasses all passes).
my $ns_one = render_effect(
    'synth/navierStokes', { iterationCount => 1, iterations => 4, zoom => 1 }, {},
    width => 8, height => 8, seed => 1, time => 0.25,
);
my $ns_four = render_effect(
    'synth/navierStokes', { iterationCount => 4, iterations => 4, zoom => 1 }, {},
    width => 8, height => 8, seed => 1, time => 0.25,
);
is(max_diff($ns_one, $ns_four), 0, 'navierStokes group loop does not multiply pass repeat');

# The pinned generated CPU kernel stores the live frame in every history slot:
# `slots[k] = (s.a < 0.5) ? cur : s` writes both ternary branches, so empty
# slots fall back to `cur`; this is a source-compatibility check for the
# canonical artifact.
my $temporal_input = render_effect(
    'synth/solid', { color => '#336699' }, undef,
    width => 8, height => 8, seed => 1, time => 0.25,
);
$js = js_apply(
    'filter/temporalAberration', $temporal_input,
    '--param', 'iterationCount=2',
);
$pl = render_effect(
    'filter/temporalAberration', { iterationCount => 2 }, { inputTex => $temporal_input },
    width => 8, height => 8, seed => 1, time => 0.25,
);
is(max_diff($js, $pl), 0, 'filter/temporalAberration history is CPU byte-exact');

for my $effect_id (qw(filter/mosaicTiles filter/stipple filter/strokes)) {
    $js = js_effect($effect_id);
    $pl = render_effect($effect_id, {}, { inputTex => $solid },
        width => 8, height => 8, seed => 1, time => 0.25);
    is(max_diff($js, $pl), 0, "$effect_id canonical rounding byte-exact");
}

# filter/scatter's jitter hash (upstream 7aa54b54) is only observable on a
# structured input: a solid input samples the same texel at every offset.
# Mirrors the authority case testPattern(pattern: uvMap).scatter(radius:
# 16.934, seed: 9).
$js = js_apply('filter/scatter', $pattern,
    '--seed', '9', '--param', 'radius=16.934', '--param', 'seed=9');
$pl = render_effect('filter/scatter', { radius => 16.934, seed => 9 },
    { inputTex => $pattern }, width => 8, height => 8, seed => 9, time => 0.25);
is(max_diff($js, $pl), 0, 'filter/scatter pcg3d jitter hash is CPU byte-exact');

# renderLandscape3d's two filtering renders are the heavy tail of this suite
# (minutes of Perl each); they live in t/05b-landscape3d.t, a sibling test
# file the sharded entrypoint runs as its own bounded shard.

done_testing();
