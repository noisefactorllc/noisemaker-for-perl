use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Scalar::Util qw(blessed);

use JSON::PP ();
use Math::Fractal::Noisemaker::DSL qw(compile_dsl);

# GAP-038: the DSL compiler rejects a constant int parameter given a
# non-integer number and a constant float parameter given a non-finite
# number, at compile time, with the pinned reference's normalizeValue
# message and the call location (noisemaker-for-cpu
# 26743342a92e08ae31bddd84da4a61f5036ebd11, src/effects/definition.js):
#
#   noise(speed: 2.5)        -> Parameter "speed" must be an integer
#   noise(speed: 1 / 0)      -> Parameter "speed" must be an integer
#   noise(speed: 0 / 0)      -> Parameter "speed" must be an integer
#   adjust(brightness: 1/0)  -> Parameter "brightness" must be a finite number
#
# Bool, member and palette parameters keep passing non-finite Numbers
# through (t/40-dsl-nonfinite-params.t), and the JSON-cloned null of a
# let-bound non-finite keeps reaching the plan for render-time validation.

my $effects = do {
    my $path = "$FindBin::Bin/../lib/Math/Fractal/Noisemaker/bundle/metadata.json";
    open my $fh, '<:raw', $path or die "cannot read bundle metadata $path: $!";
    local $/;
    JSON::PP->new->utf8->decode(scalar <$fh>)->{effects};
};

sub compile_ok {
    my ($source, $label) = @_;
    my $plan = eval { compile_dsl($source, $effects) };
    ok(defined $plan && !$@, "$label compiles") or diag($@ || 'no plan');
    return $plan;
}

sub compile_rejects {
    my ($source, $message, $line, $column, $label) = @_;
    my $plan = eval { compile_dsl($source, $effects) };
    ok(!defined $plan, "$label is rejected at compile") or diag('plan returned');
    my $error = $@;
    ok(blessed($error) && $error->isa('Math::Fractal::Noisemaker::DSL::Error'),
        "$label throws a located DslError")
        or diag('unexpected error: ' . (ref($error) || defined($error) ? $error : 'none'));
    is($error ? $error->message : undef, "<dsl>:$line:$column: $message\n",
        "$label message and call location");
}

# --- the reference probes: int parameters reject non-integer constants -------

compile_rejects(
    "search synth, filter\nnoise(speed: 2.5).write(o0)\nrender(o0)",
    'Parameter "speed" must be an integer', 2, 1,
    'noise(speed: 2.5)');
compile_rejects(
    "search synth, filter\nnoise(speed: 1 / 0).write(o0)\nrender(o0)",
    'Parameter "speed" must be an integer', 2, 1,
    'noise(speed: 1 / 0)');
compile_rejects(
    "search synth, filter\nnoise(speed: 0 / 0).write(o0)\nrender(o0)",
    'Parameter "speed" must be an integer', 2, 1,
    'noise(speed: 0 / 0)');
compile_rejects(
    "search synth, filter\nnoise(seed: 1 / 0).write(o0)\nrender(o0)",
    'Parameter "seed" must be an integer', 2, 1,
    'noise(seed: 1 / 0)');
compile_rejects(
    "search synth, filter\nnoise(octaves: 2.5).write(o0)\nrender(o0)",
    'Parameter "octaves" must be an integer', 2, 1,
    'noise(octaves: 2.5)');

# --- the reference probes: float parameters reject non-finite constants ------

compile_rejects(
    "search synth, filter\nnoise().adjust(brightness: 1 / 0).write(o0)\nrender(o0)",
    'Parameter "brightness" must be a finite number', 2, 9,
    'adjust(brightness: 1 / 0)');
compile_rejects(
    "search synth, filter\nnoise(scaleX: 1 / 0).write(o0)\nrender(o0)",
    'Parameter "scaleX" must be a finite number', 2, 1,
    'noise(scaleX: 1 / 0)');

# --- valid constants still compile --------------------------------------------

{
    my $plan = compile_ok(
        "search synth, filter\nnoise(speed: 2, seed: -0).write(o0)\nrender(o0)",
        'valid int constants (2, -0)');
    my ($step) = grep { $_->{kind} eq 'effect' && $_->{effect_id} eq 'synth/noise' }
        map { @{ $_->{steps} } } @{ $plan->{chains} };
    is($step->{params}{speed}, 2, 'int constant 2 reaches the plan');
    is(0 + $step->{params}{seed}, 0, 'int constant -0 reaches the plan');
    compile_ok(
        "search synth, filter\nnoise().adjust(brightness: 0.5).write(o0)\nrender(o0)",
        'valid float constant 0.5');
}

# --- pass-through behavior stays unchanged ------------------------------------

# A bool, member or palette parameter keeps accepting a non-finite constant,
# and a let-bound non-finite keeps resolving to the JSON null singleton that
# render-time validation rejects later (GAP-097, t/40-dsl-nonfinite-params.t).

compile_ok(
    "search synth\nnoise(ridges: 1 / 0).write(o0)\nrender(o0)",
    'bool parameter passes a non-finite constant through');
compile_ok(
    "search synth, filter\nnoise().channel(channel: 1 / 0).write(o0)\nrender(o0)",
    'member parameter passes a non-finite constant through');
compile_ok(
    "search synth, filter\nnoise().palette(index: 1 / 0).write(o0)\nrender(o0)",
    'palette parameter passes a non-finite constant through');
for my $param ('speed', 'brightness') {
    my $call = $param eq 'speed' ? 'noise(speed: x)' : 'noise().adjust(brightness: x)';
    my $plan = compile_ok(
        "search synth, filter\nlet x = 1 / 0\n$call.write(o0)\nrender(o0)",
        "let-bound null passes the $param parameter through at compile");
    my ($step) = grep {
        $_->{kind} eq 'effect' && exists $_->{params}{$param}
    } map { @{ $_->{steps} } } @{ $plan->{chains} };
    ok($step, "let-bound null reaches the $param plan entry");
}

# --- an osc() automation value is not a constant and still compiles -----------

compile_ok(
    "search synth\nnoise(speed: osc(sine)).write(o0)\nrender(o0)",
    'osc() automation still compiles for an int parameter');

done_testing();
