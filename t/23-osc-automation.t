use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use POSIX qw(strtod);
use JSON::PP qw(decode_json);

use Math::Fractal::Noisemaker::Automation qw(
    evaluate_automation
    is_automation_value
    js_round
    resolve_automation_uniform
);
use Math::Fractal::Noisemaker::DSL   qw(compile_dsl);
use Math::Fractal::Noisemaker::Renderer qw(render_dsl);

# osc() parameter automation: evaluator parity against the pinned upstream
# oracle plus DSL-level render/error contracts — port of noisemaker-cpu
# test/dsl-osc-automation.test.js against the real catalog bundle.
#
# The fixture's expected values were captured from the pinned upstream tree's
# own automation evaluator (Pipeline.prototype.resolveUniformValue) at the
# recorded sourceRevision. The JS port additionally re-proves the fixture live
# against NM_REFERENCE_ROOT with the upstream JavaScript evaluator; that leg
# needs a JS runtime and stays in noisemaker-for-cpu's own suite.
#
# JS number semantics come from correctly-rounded strtod. Perl's string-to-NV
# conversion (what JSON::PP numification uses) is not correctly rounded on all
# supported perl versions — 17-digit literals can land 1 ulp off, which would
# flip bit-exact comparisons per perl build. So the fixture's numbers are
# re-read through libc strtod: each unquoted numeric literal is wrapped in a
# sentinel string before decoding, then converted with strtod (the fixture is
# machine-generated with one `"key": value` per line, so only genuine numbers
# match).

sub _strtod_number {
    my ($value) = @_;
    return $value unless defined $value && !ref $value && $value =~ /\A__N__(.+)\z/s;
    my $literal = $1;
    return int(strtod($literal)) if $literal =~ /\A-?\d+\z/;
    return strtod($literal);
}

sub _hydrate_numbers {
    my ($node) = @_;
    if (ref $node eq 'HASH') {
        $_ = _hydrate_numbers($_) for values %$node;
    }
    elsif (ref $node eq 'ARRAY') {
        $_ = _hydrate_numbers($_) for @$node;
    }
    else {
        return _strtod_number($node);
    }
    return $node;
}

my $FIXTURE = do {
    open my $fh, '<:raw', "$FindBin::Bin/data/osc-automation-golden.json"
        or die "cannot read osc-automation-golden.json: $!";
    local $/;
    my $text = <$fh>;
    $text =~ s/("[A-Za-z0-9_]+"[ \t]*:[ \t]*)((?:-?)(?:\d+)(?:\.\d+)?(?:[eE][+-]?\d+)?)[ \t]*(?=\n|$)/$1"__N__$2"/g;
    _hydrate_numbers(decode_json($text));
};
my @SPECS = (
    undef,
    { min => 0, max => 1 },
    { min => -2, max => 3 },
    { type => 'int' },
    { type => 'int', min => 1, max => 5 },
);

sub dsl_error {
    my ($source, %opt) = @_;
    my $ok = eval { render_dsl($source, %opt); 1 };
    return undef if $ok;
    return $@;
}

# --- evaluator parity against the captured upstream oracle --------------------

{
    my $cases = $FIXTURE->{cases};
    ok(@$cases > 0, 'osc automation fixture has cases');
    my $failures = 0;
    for my $case (@$cases) {
        my $spec = $SPECS[ $case->{specIndex} ];
        my $resolved = resolve_automation_uniform($case->{config}, $case->{time}, $spec);
        # The oracle pins exact bits; compare as doubles and via their IEEE
        # patterns so a -0/+0 or 1-ulp slip cannot hide behind numeric ==.
        # Two unsigned 32-bit halves ('Q<' is unavailable on 32-bit-IV perls)
        # compare the same 64 bits exactly on every build.
        my $ok_case = defined $resolved
            && join(',', unpack('L<L<', pack('d<', $resolved)))
                eq join(',', unpack('L<L<', pack('d<', $case->{expected})));
        if (!$ok_case) {
            $failures++;
            last if $failures > 5;
        }
    }
    is($failures, 0, 'every fixture case resolves bit-exactly against the upstream oracle');
    my %kind6 = map { $_->{label} => 1 } grep { $_->{config}{oscType} == 6 } @$cases;
    my @kind6_suffixes = qw(defaults range speed2.5 offset0.3 seed42 fm-speed nested-min negative-speed);
    my @missing = grep { !$kind6{"kind6-$_"} } @kind6_suffixes;
    is_deeply(\@missing, [], 'every noise2d (kind 6) case from the upstream range is covered');
}

# --- unit contract and depth guard -------------------------------------------

{
    my $sine = { type => 'Oscillator', oscType => 0, min => 0, max => 1, speed => 1, offset => 0, seed => 1 };
    ok(abs(evaluate_automation($sine, 0.25) - 0.5) < 1e-12, 'sine at t=0.25 is 0.5');
    is(evaluate_automation($sine, 0), 0, 'sine at t=0 is 0');
    ok(abs(evaluate_automation($sine, 1)) < 1e-12, 'sine at t=1 is 0');
    ok(is_automation_value($sine), 'is_automation_value accepts an Oscillator');
    ok(!is_automation_value({ type => 'Midi' }), 'is_automation_value rejects a Midi value');
    ok(!is_automation_value({ type => 'Audio' }), 'is_automation_value rejects an Audio value');
    ok(!is_automation_value({ type => 'Unexpected' }), 'is_automation_value rejects other automation types');
    # Depth > 8 collapses nested fields to the range-scaled zero, as upstream's
    # evaluator does; the top-level oscillator still evaluates deterministically.
    my $deep = $sine;
    $deep = { type => 'Oscillator', oscType => 0, min => $deep, max => 1, speed => 1, offset => 0, seed => 1 }
        for 1 .. 10;
    my $deep_value = evaluate_automation($deep, 0.5);
    ok((!ref $deep_value) && $deep_value == $deep_value
        && $deep_value >= 0 && $deep_value <= 1, 'depth guard keeps the 0..1 contract');
}

# --- DSL-level renders --------------------------------------------------------

{
    my $time = 0.25;
    my $animated = render_dsl(
        "search synth, filter\nnoise().threshold(level: osc(type: sine, min: 0.1, max: 0.4)).write(o0)\nrender(o0)",
        width => 3, height => 2, time => $time,
    );
    my $expected_value = evaluate_automation(
        { type => 'Oscillator', oscType => 0, min => 0.1, max => 0.4, speed => 1, offset => 0, seed => 1 }, $time);
    my $numeric = render_dsl(
        'search synth, filter' . "\n"
            . 'noise().threshold(level: ' . sprintf('%.17g', $expected_value) . ").write(o0)\nrender(o0)",
        width => 3, height => 2, time => $time,
    );
    is($animated->to_rgba8, $numeric->to_rgba8,
        'an osc() parameter renders byte-identically to its resolved numeric value');
}

{
    my $source = "search synth, filter\nnoise().threshold(level: osc(type: tri)).write(o0)\nrender(o0)";
    my $early  = render_dsl($source, width => 2, height => 1, time => 0.1);
    my $mid    = render_dsl($source, width => 2, height => 1, time => 0.5);
    isnt($early->to_rgba8, $mid->to_rgba8, 'an osc() value animates across time');
}

{
    # The conditional int selector receives Math.round of the resolved automation
    # value (upstream resolveUniformValue's spec.type === 'int' contract); a
    # fractional value leaking into the integer uniform would render differently.
    my $time = 0.25;
    my $raw  = evaluate_automation(
        { type => 'Oscillator', oscType => 0, min => 0, max => 1, speed => 1, offset => 0, seed => 1 }, $time);
    my $result = render_dsl(
        "search synth, filter\nnoise().invert(mode: osc(type: sine)).write(o0)\nrender(o0)",
        width => 2, height => 1, time => $time,
    );
    my $numeric = render_dsl(
        'search synth, filter' . "\n"
            . 'noise().invert(mode: ' . js_round($raw) . ").write(o0)\nrender(o0)",
        width => 2, height => 1, time => $time,
    );
    is($result->to_rgba8, $numeric->to_rgba8,
        'int choices params round the resolved automation value');
    my $mode0 = render_dsl("search synth, filter\nnoise().invert(mode: 0).write(o0)\nrender(o0)",
        width => 2, height => 1, time => $time);
    my $mode1 = render_dsl("search synth, filter\nnoise().invert(mode: 1).write(o0)\nrender(o0)",
        width => 2, height => 1, time => $time);
    isnt($mode0->to_rgba8, $mode1->to_rgba8, 'the rounded selection is observable');
}

{
    # An iterated step re-resolves its osc() params against each iteration's own
    # rewound time (the JS refreshIterationParams contract).
    my $time   = 0.25;
    my $early  = render_dsl(
        "search synth, filter\nnoise().write(o0)\nread(o0).feedback(mix: osc(type: tri), iterationCount: 6).write(o1)\nrender(o1)",
        width => 8, height => 8, time => $time,
    );
    my $later  = render_dsl(
        "search synth, filter\nnoise().write(o0)\nread(o0).feedback(mix: osc(type: tri), iterationCount: 6).write(o1)\nrender(o1)",
        width => 8, height => 8, time => $time + 0.5,
    );
    isnt($early->to_rgba8, $later->to_rgba8,
        'an iterated step animates its osc() params across rewound iteration time');
}

# --- compile-error contracts ---------------------------------------------------

{
    my $pixels = sub { render_dsl($_[0], width => 1, height => 1)->to_rgba8 };
    # An osc() whose first positional is not an oscKind member is not an
    # oscillator upstream: the parameter takes its default.
    my $threshold_default = $pixels->("search synth, filter\nnoise().threshold().write(o0)\nrender(o0)");
    is($pixels->("search synth, filter\nnoise().threshold(level: osc(wobble)).write(o0)\nrender(o0)"),
        $threshold_default, 'a bare unknown kind name takes the parameter default');
    is($pixels->("search synth, filter\nnoise().threshold(level: osc(7)).write(o0)\nrender(o0)"),
        $threshold_default, 'a bare numeric kind takes the parameter default');
    my $err = dsl_error("search synth, filter\nnoise().threshold(level: osc(type: sine, phase: 1)).write(o0)\nrender(o0)",
        width => 1, height => 1);
    like($err, qr/osc\(\) unknown parameter 'phase'; valid: type, min, max, speed, offset, seed/, 'unknown parameter is a DslError');
    $err = dsl_error("search synth, filter\nnoise().threshold(level: osc(type: sine, min: [1, 2])).write(o0)\nrender(o0)",
        width => 1, height => 1);
    like($err, qr/osc\(\) min must be a number or a nested osc\(\)/, 'non-numeric field is a DslError');
    # A color param takes its declared default for a non-oscillator osc() call
    # (S002), so the render matches the parameterless program.
    my $solid_default = $pixels->("search synth\nsolid().write(o0)\nrender(o0)");
    is($pixels->("search synth\nsolid(color: osc(sine)).write(o0)\nrender(o0)"),
        $solid_default, 'a color param takes its default for a non-oscillator osc()');
}

{
    my $nested = 'osc(type: sine)';
    $nested = "osc(type: sine, min: $nested)" for 1 .. 9;
    my $err = dsl_error(
        "search synth, filter\nnoise().threshold(level: $nested).write(o0)\nrender(o0)", width => 1, height => 1);
    like($err, qr/Automation nesting exceeds the maximum depth of 8/,
        'osc() nesting beyond the upstream depth limit is rejected at compile time');
}

{
    my $time = 0.25;
    my $bound = render_dsl(
        "search synth, filter\nlet wobble = osc(type: sine, min: 0.1, max: 0.4)\n"
            . "noise().threshold(level: wobble).write(o0)\nrender(o0)",
        width => 3, height => 2, time => $time,
    );
    my $expected_value = evaluate_automation(
        { type => 'Oscillator', oscType => 0, min => 0.1, max => 0.4, speed => 1, offset => 0, seed => 1 }, $time);
    my $numeric = render_dsl(
        'search synth, filter' . "\n"
            . 'noise().threshold(level: ' . sprintf('%.17g', $expected_value) . ").write(o0)\nrender(o0)",
        width => 3, height => 2, time => $time,
    );
    is($bound->to_rgba8, $numeric->to_rgba8, 'a binding can hold an osc() value for reuse across steps');
}

# The DSL warns and ignores midi()/audio() value calls (upstream 36e8752: MIDI
# and audio input are unsupported in CPU ports); the parameter keeps its
# default, so the program renders exactly like the same program without the
# unsupported input value. This is the port of test/dsl-midi-audio.test.js.
{
    my @CALLS = (
        ['midi', 'midi(channel: 1, min: 0.8)'],
        ['audio', 'audio(band: audioBand.low, min: 0.8)'],
    );
    for my $case (@CALLS) {
        my ($call, $value) = @$case;
        my $source = "search synth\nnoise(seed: 1, scaleX: $value).write(o0)\nrender(o0)";
        my ($warnings, $result);
        {
            my $buf;
            open my $olderr, '>&', \*STDERR or die "dup STDERR: $!";
            close(STDERR);
            open(STDERR, '>', \$buf) or die "redirect STDERR: $!";
            $result = eval { render_dsl($source, width => 8, height => 8, seed => 1, time => 0.25) };
            close(STDERR);
            open(STDERR, '>&', $olderr) or die "restore STDERR: $!";
            close $olderr;
            $warnings = () = ($buf // '') =~ /Warning: $call\(\) is unsupported in CPU ports; real-time input is unavailable/g;
        }
        ok(defined $result, "$call() compiles despite the warning");
        is($warnings, 1, "$call() warns exactly once");
        my $baseline = render_dsl("search synth\nnoise(seed: 1).write(o0)\nrender(o0)",
            width => 8, height => 8, seed => 1, time => 0.25);
        is($result->to_rgba8, $baseline->to_rgba8, "$call() renders the offline parameter default");
    }

    # Unsupported input in a binding or an osc() field warns once and either
    # keeps the oscillator (speed falls back to its default 1) or the parameter
    # default, matching cpu compileDsl's undefined value handling.
    for my $source (
        "search synth\nlet rate = midi(channel: 1, min: 0.8)\nnoise(scaleX: rate).write(o0)\nrender(o0)",
        "search synth\nnoise(scaleX: osc(type: sine, speed: audio(band: low))).write(o0)\nrender(o0)",
    ) {
        my ($warnings, $result);
        {
            my $buf;
            open my $olderr, '>&', \*STDERR or die "dup STDERR: $!";
            close(STDERR);
            open(STDERR, '>', \$buf) or die "redirect STDERR: $!";
            $result = eval { render_dsl($source, width => 8, height => 8, seed => 1, time => 0.25) };
            close(STDERR);
            open(STDERR, '>&', $olderr) or die "restore STDERR: $!";
            close $olderr;
            $warnings = () = ($buf // '') =~ /Warning: (?:midi|audio)\(\) is unsupported in CPU ports; real-time input is unavailable/g;
        }
        ok(defined $result, 'unsupported input in a binding or osc() field still compiles');
        is($warnings, 1, 'unsupported input warns exactly once');
        my $value = compile_dsl($source, Math::Fractal::Noisemaker::Renderer::meta()->{effects})->{chains}[0]{steps}[0]{params}{scaleX};
        if (is_automation_value($value)) {
            is($value->{speed}, 1, 'the oscillator keeps its fallback speed');
        }
        else {
            is($value, undef, 'the parameter keeps its default');
        }
    }
}

# --- GAP-100: osc() enum resolution, excess positionals, non-oscillator
# fallback and S002 diagnostics (port of the compile legs of
# test/dsl-osc-automation.test.js; the NM_REFERENCE_ROOT authority legs stay
# in noisemaker-for-cpu's own suite).
{
    my $effects = Math::Fractal::Noisemaker::Renderer::meta()->{effects};
    my $compile = sub { compile_dsl("search synth, filter, mixer\n$_[0]\nrender(o0)", $effects) };
    my $param_of = sub {
        my ($program, $func, $name) = @_;
        for my $chain (@{ $program->{chains} }) {
            for my $step (@{ $chain->{steps} }) {
                return $step->{params}{$name} if ($step->{effect_id} // '') =~ /\/\Q$func\E\z/;
            }
        }
        return undef;
    };
    my $diags = sub { [map { { code => $_->{code}, severity => $_->{severity}, message => $_->{message} } } @{ $_[0]{diagnostics} }] };
    my $out_of_range = sub { +{ code => 'S002', severity => 'warning', message => "Argument out of range for '$_[0]' in $_[1]()" } };
    my $unresolved = sub {
        +{ code => 'S002', severity => 'warning',
           message => defined $_[0] ? "osc() type must resolve to a supported enum value: '$_[0]'"
                                    : 'osc() type must resolve to a supported enum value' };
    };
    my $scale_x_default = $effects->{'synth/noise'}{params}{scaleX}{default};

    # The six slots fill in order and every further positional is dropped
    # without being evaluated or diagnosed.
    for my $case (
        ['osc(oscKind.sine, 0, 1, 1, 0, 1, 999)', {}],
        ['osc(oscKind.sine, 0, 1, 1, 0, 1, 999, 5)', {}],
        ['osc(oscKind.sine, 0, 1, 1, 0, 1, unknownVar)', {}],
        ['osc(type: oscKind.sine, 0, 1, 1, 0, 1, 999)', {}],
        ['osc(type: oscType.linear, 0, 1, 1, 0, 1, 7)', { oscType => 1 }],
        ['osc(oscKind.tri, 0.2, 0.8, 2, 0.1, 3, 99)',
            { oscType => 1, min => 0.2, max => 0.8, speed => 2, offset => 0.1, seed => 3 }],
        ['osc(sine, 0, 1, 1, 0, 1, speed: 2)', { speed => 2, offset => 1, seed => 0 }],
    ) {
        my ($call, $fields) = @$case;
        my $program = $compile->("noise(scaleX: $call).write(o0)");
        my $value = $param_of->($program, 'noise', 'scaleX');
        is(ref $value eq 'HASH' && $value->{type}, 'Oscillator', "$call is an oscillator");
        my %shape = (%$value);
        is($shape{oscType}, exists $fields->{oscType} ? $fields->{oscType} : 0, "$call oscType");
        is($shape{min},  $fields->{min}    // 0, "$call min");
        is($shape{max},  $fields->{max}    // 1, "$call max");
        is($shape{speed},  $fields->{speed}  // 1, "$call speed");
        is($shape{offset}, $fields->{offset} // 0, "$call offset");
        is($shape{seed},   $fields->{seed}   // 1, "$call seed");
        is_deeply($diags->($program), [], "$call diagnostics");
    }

    # An osc() call with no type keyword, no oscKind member first, and keywords
    # other than the oscillator's own is not an oscillator: the parameter takes
    # its default with S002.
    for my $body (
        'noise(scaleX: osc(sine, 0, 1, 1, 0, 1, 999)).write(o0)',
        'noise(scaleX: osc(sine, 0, 1, 1, 0, 1)).write(o0)',
        'noise(scaleX: osc(oscType.linear, 2, 8)).write(o0)',
        'noise(scaleX: osc(tri)).write(o0)',
        'noise(scaleX: osc(1, 0, 1)).write(o0)',
        'noise(scaleX: osc(sine, foo: 1)).write(o0)',
        'noise(scaleX: osc(sine, unknownVar)).write(o0)',
        "let k = oscKind.sine\nnoise(scaleX: osc(k, 0, 1)).write(o0)",
        "let o = osc(sine, 0, 1)\nnoise(scaleX: o).write(o0)",
    ) {
        my $program = $compile->($body);
        is($param_of->($program, 'noise', 'scaleX'), $scale_x_default, "fallback: $body");
        is_deeply($diags->($program), [ $out_of_range->('scaleX', 'noise') ], "fallback diagnostics: $body");
    }

    for my $case (
        ['noise(octaves: osc(sine, 0, 1)).write(o0)', 'noise', 'octaves'],
        ['noise(seed: osc(sine, 0, 1)).write(o0)', 'noise', 'seed'],
        ['noise(wrap: osc(sine)).write(o0)', 'noise', 'wrap'],
        ['noise(colorMode: osc(sine)).write(o0)', 'noise', 'colorMode'],
        ['solid(color: osc(sine)).write(o0)', 'solid', 'color'],
        ['noise().tint(color: osc(sine)).write(o0)', 'tint', 'color'],
        ['media(imageSize: osc(sine)).write(o0)', 'media', 'imageSize'],
        ['mandelbrot(invert: osc(sine)).write(o0)', 'mandelbrot', 'invert'],
    ) {
        my ($body, $func, $name) = @$case;
        my $program = $compile->($body);
        my $spec_default;
        for my $chain (@{ $program->{chains} }) {
            for my $step (@{ $chain->{steps} }) {
                if (($step->{effect_id} // '') =~ /\/\Q$func\E\z/) {
                    $spec_default = $effects->{ $step->{effect_id} }{params}{$name}{default};
                }
            }
        }
        # A JSON boolean default normalizes to its number on both sides.
        my $norm = sub { my $v = shift; return (ref $v && JSON::PP::is_bool($v)) ? 0 + $v : $v };
        is_deeply($norm->($param_of->($program, $func, $name)), $norm->($spec_default), "typed fallback: $body");
        is_deeply($diags->($program), [ $out_of_range->($name, $func) ], "typed fallback diagnostics: $body");
    }

    # Member parameters fall back to their declared default without S002;
    # string parameters reject with S001.
    my $palette_fallback = $compile->('noise().palette(index: osc(sine)).write(o0)');
    is($param_of->($palette_fallback, 'palette', 'index'),
        $effects->{'filter/palette'}{params}{index}{default}, 'member parameter takes its default');
    is_deeply($diags->($palette_fallback), [], 'member parameter emits no diagnostic');
    my $string_err = eval { $compile->('noise().text(text: osc(sine)).write(o0)'); 1 } ? undef : $@;
    ok(defined $string_err && $string_err->code eq 'S001'
        && "$string_err" =~ /String parameter 'text' requires a quoted string literal, got Call\n\z/,
        'a string parameter rejects a non-oscillator osc() with S001');

    # Diagnostics follow parameter definition order regardless of argument
    # write order.
    my $ordered_a = $compile->('noise(scaleX: osc(sine, 0, 1), octaves: osc(sine)).write(o0)');
    my $ordered_b = $compile->('noise(octaves: osc(sine), scaleX: osc(sine, 0, 1)).write(o0)');
    is_deeply($diags->($ordered_a), [ $out_of_range->('octaves', 'noise'), $out_of_range->('scaleX', 'noise') ],
        'diagnostics order follows the parameter order (keyword last)');
    is_deeply($diags->($ordered_b), [ $out_of_range->('octaves', 'noise'), $out_of_range->('scaleX', 'noise') ],
        'diagnostics order follows the parameter order (keyword first)');

    for my $case (['osc(sine, min: 0.2)', { min => 0.2 }], ['osc(min: 0.2)', { min => 0.2 }], ['osc()', {}]) {
        my ($call, $fields) = @$case;
        my $program = $compile->("noise(scaleX: $call).write(o0)");
        my $value = $param_of->($program, 'noise', 'scaleX');
        is($value->{oscType}, 0, "$call keeps the default kind");
        is($value->{min}, $fields->{min} // 0, "$call min");
        is_deeply($diags->($program), [], "$call diagnostics");
    }

    # A type that names no kind from 0 to 6 falls back to 0 with S002, labelled
    # as the authority labels it.
    for my $case (
        ['oscType.nope', 'oscType.nope'], ['oscKind.nope', 'oscKind.nope'], ['foo.bar', 'foo.bar'],
        ['oscKind.sine.x', 'oscKind.sine.x'], ['zzz', 'zzz'], ['linear', 'linear'],
        ['9', '9'], ['2.5', '2.5'], ['-1', '-1'], ['true', 'true'], ['false', '[Boolean]'],
        ['midiMode.polyPressure', 'midiMode.polyPressure'], ['1 + 9', '10'], ['[1, 2]', '[ArrayLiteral]'],
        ['vec3(1, 2, 3)', 'vec3'], ['#ff0000', '1,0,0,1'], ['osc(type: sine)', '[Oscillator]'],
        ['osc(sine)', undef],
    ) {
        my ($type, $label) = @$case;
        my $program = $compile->("noise(scaleX: osc(type: $type)).write(o0)");
        my $value = $param_of->($program, 'noise', 'scaleX');
        is($value->{oscType}, 0, "unresolved type $type falls back to 0");
        is_deeply($diags->($program), [ $unresolved->($label) ], "unresolved type $type diagnostic");
    }

    my $let_osc = $compile->("let o = osc(type: sine)\nnoise(scaleX: osc(type: o)).write(o0)");
    is($param_of->($let_osc, 'noise', 'scaleX')->{oscType}, 0, 'an oscillator let type falls back to 0');
    is_deeply($diags->($let_osc), [ $unresolved->('[Oscillator]') ], 'the oscillator let diagnostic');

    my $positional_nope = $compile->('noise(scaleX: osc(oscKind.nope, 0, 1)).write(o0)');
    is($param_of->($positional_nope, 'noise', 'scaleX')->{oscType}, 0, 'an unknown oscKind member falls back to 0');
    is_deeply($diags->($positional_nope), [ $unresolved->('oscKind.nope') ], 'the unknown member diagnostic');

    for my $case (['synth.noise.colorMode.rgb', 1], ['palette.fiveG', 2], ['tri', 1], ['sine', 0], ['0', 0]) {
        my ($type, $kind) = @$case;
        my $program = $compile->("noise(scaleX: osc(type: $type)).write(o0)");
        is($param_of->($program, 'noise', 'scaleX')->{oscType}, $kind, "resolved type $type");
        is_deeply($diags->($program), [], "resolved type $type diagnostics");
    }

    for my $body ('noise(scaleX: osc(type: "sine")).write(o0)',
                  "let s = \"sine\"\nnoise(scaleX: osc(type: s)).write(o0)") {
        my $err = eval { $compile->($body); 1 } ? undef : $@;
        ok(defined $err && $err->code eq 'S001'
            && "$err" =~ /String literal not allowed for osc\(\) type: 'sine'\n\z/,
            "string literal type rejects with S001: $body");
    }
    for my $case (
        ['', "String literal not allowed for osc() type: '[String]'"],
        ['type', 'String literal not allowed for osc() type'],
    ) {
        my ($literal, $tail) = @$case;
        my $err = eval { $compile->("noise(scaleX: osc(type: \"$literal\")).write(o0)"); 1 } ? undef : $@;
        ok(defined $err && $err->code eq 'S001' && "$err" =~ /\Q$tail\E\n\z/,
            "string literal type '$literal' rejects with S001: $tail");
    }
    my $unknown_kw = eval { $compile->('noise(scaleX: osc(oscKind.sine, foo: 1)).write(o0)'); 1 } ? undef : $@;
    like("$unknown_kw", qr/osc\(\) unknown parameter 'foo'/, 'an unknown osc keyword still rejects');
}

done_testing();
