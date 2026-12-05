use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Scalar::Util qw(blessed);

use JSON::PP ();
use Math::Fractal::Noisemaker::DSL qw(compile_dsl);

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

# --- the four issue probes cross-checked against the pinned reference --------

{
    use lib "$FindBin::Bin/../scripts";
    use ParityOracle qw(resolve_oracle);
    use File::Spec;
    use File::Temp ();

    my @PROBES = (
        ["search synth, filter\nnoise(speed: 2.5).write(o0)\nrender(o0)",
         'noise(speed: 2.5)'],
        ["search synth, filter\nnoise(speed: 1 / 0).write(o0)\nrender(o0)",
         'noise(speed: 1 / 0)'],
        ["search synth, filter\nnoise(speed: 0 / 0).write(o0)\nrender(o0)",
         'noise(speed: 0 / 0)'],
        ["search synth, filter\nnoise().adjust(brightness: 1 / 0).write(o0)\nrender(o0)",
         'noise().adjust(brightness: 1 / 0)'],
    );

    my $configured = defined $ENV{NOISEMAKER_CPU_DIR};
    my $cpu_dir = eval { resolve_oracle() };
    if ($configured && !$cpu_dir) {
        BAIL_OUT('Reference verification failed: ' . ($@ || 'unknown resolution error'));
    }
    my $node_version = eval { qx{node --version 2>/dev/null} } // '';
    my $has_node = $node_version =~ /\Av\d/ ? 1 : 0;
    my $skip = !$cpu_dir
        ? 'pinned noisemaker-for-cpu oracle could not be resolved and verified: '
            . ($@ || 'no pinned noisemaker-for-cpu available')
        : !$has_node ? 'node is unavailable' : '';
    if ($skip) {
        SKIP: {
            skip $skip, 1 + 2 * scalar @PROBES;
        }
    }
    else {
    my $tmp = File::Temp::tempdir(CLEANUP => 1);
    my $probe_js = File::Spec->catfile($tmp, 'probe.mjs');
    open my $fh, '>:raw', $probe_js or die "cannot write probe script: $!";
    print {$fh} <<"JS";
const base = process.env.ORACLE_DIR
const { compileDsl } = await import('file:///' + encodeURI(base) + '/src/dsl/compiler.js')
const { createDefaultRegistry } = await import('file:///' + encodeURI(base) + '/src/effects/catalog.js')
const registry = createDefaultRegistry()
const programs = @{[JSON::PP->new->canonical->encode([map { $_->[0] } @PROBES])]}
for (const source of programs) {
    try {
        compileDsl(source, registry)
        console.log(JSON.stringify({ ok: true }))
    } catch (err) {
        console.log(JSON.stringify({ ok: false, message: String(err.message).trim() }))
    }
}
JS
    close $fh;
    my $reference_raw = do {
        local $ENV{ORACLE_DIR} = $cpu_dir;
        `node "$probe_js" 2>&1`;
    };
    my @reference = map { defined $_ ? JSON::PP::decode_json($_) : () }
        grep { /\S/ } split /\n/, $reference_raw;
    is(scalar @reference, scalar @PROBES, 'the reference answered every probe')
        or diag("node output: $reference_raw");

    for my $index (0 .. $#PROBES) {
        my ($source, $label) = @{ $PROBES[$index] };
        my $reference = $reference[$index];
        my $port_ok = eval { compile_dsl($source, $effects); 1 };
        my $port_error = $@;
        if ($reference->{ok}) {
            ok($port_ok, "$label: the reference accepts it and so does the port")
                or diag('port error: ' . (defined $port_error ? $port_error : 'none'));
        }
        else {
            ok(!$port_ok, "$label: the reference rejects it at compile and so does the port")
                or diag('the port compiled the program');
            is($port_ok ? '' : (blessed($port_error) ? $port_error->message : "$port_error"),
                $reference->{message} ? $reference->{message} . "\n" : '',
                "$label: the port rejection matches the reference message and location");
        }
    }
    }
}

done_testing();
