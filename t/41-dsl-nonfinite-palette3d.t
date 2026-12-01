use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use POSIX ();

use Math::Fractal::Noisemaker::Renderer qw(render_dsl);

# Runtime render coverage for the DSL non-finite argument work (t/40's
# palette3d compile cases): the volume renderer path with a non-finite or
# JSON-cloned null palette index. The source test
# (noisemaker-cpu test/dsl-nonfinite-params.test.js) drives these programs
# through noise3d, whose published volume cost is a multi-minute render in
# this port; cellularAutomata3d at one iteration feeds the identical
# palette3d + render3d runtime path (member coercion, the palette-index guard
# in the transpiled volume kernel, and the render3d uniform path) inside the
# bounded suite time.

my $INF = 9**9**9;

my @CASES = (
    [ '1 / 0', 0 ],
    [ '-1 / 0', 0 ],
    [ '0 / 0', 0 ],
    [ '1 / 0', 1 ],
    [ '-1 / 0', 1 ],
    [ '0 / 0', 1 ],
);

for my $entry (@CASES) {
    my ($value, $bound) = @$entry;
    my $program = "search synth3d, filter3d, render\n";
    $program .= "let x = $value\n" if $bound;
    $program .= "cellularAutomata3d(volumeSize: x16, iterationCount: 1)"
        . ".palette3d(volumeSize: x16, index: " . ($bound ? 'x' : $value) . ")"
        . ".render3d(volumeSize: v16).write(o0)\nrender(o0)";
    my $surface = eval {
        render_dsl($program, width => 8, height => 8, time => 0.25, seed => 1);
    };
    ok($surface, "palette3d(index: $value, bound=$bound) renders") or diag($@ || 'no surface');
    next unless $surface;
    is(scalar @{ $surface->data }, 8 * 8 * 4, "palette3d(index: $value, bound=$bound) surface size");
    my $bad = grep { !defined $_ || $_ != $_ || abs($_) == $INF } @{ $surface->data };
    is($bad, 0, "palette3d(index: $value, bound=$bound) output is finite");
}

done_testing();
