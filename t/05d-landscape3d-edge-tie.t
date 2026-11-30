use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/../scripts";
use ParityOracle qw(resolve_oracle);
use File::Spec;
use File::Temp ();

# Cross-language parity: renderLandscape3d's pinned voxel path at upstream
# 3d798150 pins its ray setup to exact binary32 values, including the pinned
# pan arithmetic (py = pin(uy + panY), ux/uy from divRound), so that
# edge-grazing DDA rays evaluate identically across shader compilers and
# backends. This file runs its own bounded shard: each case takes minutes of
# Perl, so it is separate from t/05b and t/05c.

use Math::Fractal::Noisemaker::PNG qw(decode_png);
use Math::Fractal::Noisemaker::Renderer qw(render_dsl);

# The oracle resolves in the same order scripts/parity-summary uses:
# NOISEMAKER_CPU_DIR when it verifies, then a sibling checkout, then the
# exact scripts/oracle-lock.json revision installed in the provisioning
# cache root, verified against the recorded runtime digest.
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

plan skip_all => 'JS oracle (node + noisemaker-cpu) not available'
    unless _quiet_system(undef, 'node', '--version') == 0;
pass('reference runtime matches the recorded oracle pin');

my $TMP = File::Temp::tempdir(CLEANUP => 1);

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

sub js_dsl {
    my ($source, $width, $height) = @_;
    my $in  = File::Spec->catfile($TMP, 'program.dsl');
    my $out = File::Spec->catfile($TMP, 'js-dsl.png');
    open my $program_fh, '>', $in or die $!;
    print {$program_fh} $source;
    close $program_fh;
    my @cmd = (
        'node', $CLI, 'render', '-',
        '--width', $width, '--height', $height, '--seed', 1, '--time', 0.25,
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

# The white cliff (gradient threshold heights, solid tex) puts vertical voxel
# faces at cell boundaries, so edge-grazing DDA rays cross two boundaries at
# one distance and exposedFace decides the visible face. A panY of 0.25 puts
# py = pin(uy + panY), with uy from divRound, exactly on integer voxel y
# boundaries for this odd-width frame. The comparison runs the same source
# through the reference and the port and requires byte identity.
my $source = "search synth, filter, synth3d, render\n"
    . "gradient(type: linear, color1: #000000, color2: #ffffff).threshold(level: 0.5, sharpness: 1).write(o1)\n"
    . "solid(color: #ffffff).write(o2)\n"
    . "heightmap3d(heightTex: read(o1), tex: read(o2), volumeSize: x16, heightScale: 1, baseHeight: 0)"
    . ".renderLandscape3d(panY: 0.25, filtering: voxel).write(o0)\nrender(o0)";
my $js = js_dsl($source, 33, 33);
my $pl = render_dsl($source, width => 33, height => 33, seed => 1, time => 0.25);
is(max_diff($js, $pl), 0, 'renderLandscape3d voxel edge-tie panY is CPU byte-exact');

done_testing();
