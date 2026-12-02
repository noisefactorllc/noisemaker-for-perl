use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use JSON::PP ();

use Math::Fractal::Noisemaker::DSL qw(tokenize_dsl parse_dsl compile_dsl);
use Math::Fractal::Noisemaker::Renderer qw(render_dsl);

# Port of the pure tokenizer/parser/compiler tests in noisemaker-python
# tests/test_dsl.py (rendering-oracle tests excluded), plus a few render_dsl
# integration checks. Compile tests run against the real bundle metadata,
# exactly as the Python tests pass _meta()["effects"].

my $effects = do {
    my $path = "$FindBin::Bin/../lib/Math/Fractal/Noisemaker/bundle/metadata.json";
    open my $fh, '<:raw', $path or die "cannot read bundle metadata $path: $!";
    local $/;
    JSON::PP->new->utf8->decode(scalar <$fh>)->{effects};
};

# Run $code, returning '' on success or the stringified exception.
sub err_str {
    my ($code) = @_;
    my $ok = eval { $code->(); 1 };
    return $ok ? '' : "$@";
}

# --- tokenizer: lexeme classification ---------------------------------------

{
    my $tokens = tokenize_dsl("search synth\nnoise(scaleX: 8).write(o0)");
    my %types = map { $_->{type} => 1 } @$tokens;
    ok($types{keyword}, 'tokenize: keyword classified (search)');
    ok($types{surface}, 'tokenize: surface classified (o0)');
    is($tokens->[-1]{type}, 'eof', 'tokenize: stream ends with eof');
    my $color = tokenize_dsl('#3af')->[0];
    is($color->{type},   'color', 'tokenize: color token type');
    is($color->{lexeme}, '#3af',  'tokenize: color token lexeme');
}

# Mirrors upstream commit e9b37133 (limit lexer keywords to own properties): a
# lexeme named like an Object prototype property must lex as an identifier and
# bind as a let variable. %KEYWORDS is an own-name hash keyed by the exact
# lexeme, so no inherited lookup can turn those names into keywords.
{
    for my $name (qw(toString valueOf constructor hasOwnProperty __proto__)) {
        is(tokenize_dsl($name)->[0]{type}, 'identifier',
            "tokenize: prototype-property name lexes as an identifier ($name)");
    }
    is_deeply(
        [map { $_->{type} } @{ tokenize_dsl('scale.toString') }],
        ['identifier', 'punctuation', 'identifier', 'eof'],
        'tokenize: dotted prototype-property access lexes as two identifiers'
    );
    my $program = "search synth\n"
        . "let constructor = 2\n"
        . "noise(scaleX: constructor).write(o0)\n"
        . "render(o0)\n";
    my $plan = compile_dsl($program, $effects);
    is($plan->{chains}[0]{steps}[0]{params}{scaleX}, 2,
        'compile: prototype-property name binds as a let variable');
}

# --- parser: program shape ---------------------------------------------------

{
    my $ast = parse_dsl("search synth, filter\nsolid(color: #336699).invert().write(o0)\nrender(o0)");
    is_deeply($ast->{search}, ['synth', 'filter'], 'parse: search namespaces');
    is(scalar @{ $ast->{chains} }, 1, 'parse: one chain');
    is_deeply(
        [map { $_->{name} } @{ $ast->{chains}[0]{calls} }],
        ['solid', 'invert', 'write'],
        'parse: chain call names'
    );
    is($ast->{render}{name}, 'o0', 'parse: render surface');
}

{
    my $ast = parse_dsl("search render\nrender(o0)");
    is_deeply($ast->{search}, ['render'], 'parse: reserved render token is valid in search namespace list');
}

# --- compiler: resolution + surface split ------------------------------------

{
    my $plan = compile_dsl("search synth, mixer\nnoise().cellSplit(tex: o1).write(o0)\nrender(o0)", $effects);
    my $step = $plan->{chains}[0]{steps}[1];
    is($step->{effect_id}, 'mixer/cellSplit', 'compile: effect id resolved through search');
    is_deeply($step->{surfaces}{tex}, ['surface', 'o1'], 'compile: surface param split to marker');
}

{
    my $plan = compile_dsl("search synth\nsolid().write(o3)", $effects);
    is($plan->{render_surface}, 'o3', 'compile: render surface defaults to last write');
}

# --- error paths -------------------------------------------------------------

{
    my $ok = eval { compile_dsl("solid().write(o0)\nrender(o0)", $effects); 1 };
    my $err = $@;
    ok(!$ok, 'error: missing search directive dies');
    isa_ok($err, 'Math::Fractal::Noisemaker::DSL::Error', 'error object');
    like("$err", qr/^<dsl>:\d+:\d+: Missing required search directive\n$/,
        'error: located, newline-terminated message');
}

like(
    err_str(sub { compile_dsl("search synth\nwat().write(o0)\nrender(o0)", $effects) }),
    qr/Unknown effect "wat" in search namespaces synth/,
    'error: unknown effect'
);
like(
    err_str(sub { compile_dsl("search synth\nnoise(bogus: 1).write(o0)\nrender(o0)", $effects) }),
    qr/Unknown parameter "bogus" for synth\/noise; accepted: type, octaves, scaleX, scaleY, seed, wrap, ridges, loopOffset, loopScale, speed, colorMode/,
    'error: unknown parameter lists accepted params in paramOrder'
);
like(
    err_str(sub { compile_dsl("search synth\nnoise()\nrender(o0)", $effects) }),
    qr/Generator chain must end with write/,
    'error: generator chain must end with write'
);
{
    # Mixed positional and named arguments now compile: keywords claim their
    # own slots and positionals fill the remaining unclaimed slots
    # (test/dsl.test.js).
    my $plan = compile_dsl("search synth\nnoise(4, seed: 2).write(o0)\nrender(o0)", $effects);
    is_deeply($plan->{chains}[0]{steps}[0]{params}, { type => 4, seed => 2 },
        'mixed positional and named arguments compile');
}
like(
    err_str(sub { parse_dsl("search synth\nnoise().write(o9)") }),
    qr/Surface reference must be o0 through o7/,
    'error: surface reference out of range'
);
like(
    err_str(sub { tokenize_dsl("noise(scaleX: 1e)") }),
    qr/Invalid numeric literal "1e"/,
    'error: malformed numeric literal is a DslError'
);

# --- typed volume and loop chains ------------------------------------------

my $typed_effects = {
    %$effects,
    'synth3d/noise3d' => {
        namespace => 'synth3d', func => 'noise3d', kind => 'generator',
        domain => 'volume-generator', params => {}, paramOrder => [], passes => [],
    },
    'synth3d/reactionDiffusion3d' => {
        namespace => 'synth3d', func => 'reactionDiffusion3d', kind => 'generator',
        domain => 'volume-generator', iterated => 1,
        params => { iterationCount => { type => 'int', default => 60 } },
        paramOrder => ['iterationCount'], passes => [],
    },
    'synth3d/shape3d' => {
        namespace => 'synth3d', func => 'shape3d', kind => 'generator',
        domain => 'volume-generator', params => {}, paramOrder => [], passes => [],
    },
    'filter3d/palette3d' => {
        namespace => 'filter3d', func => 'palette3d', kind => 'filter',
        domain => 'volume-filter', params => {}, paramOrder => [], passes => [],
    },
    'render/render3d' => {
        namespace => 'render', func => 'render3d', kind => 'filter',
        domain => 'volume-renderer', params => {}, paramOrder => [], passes => [],
    },
    'render/loopBegin' => {
        namespace => 'render', func => 'loopBegin', kind => 'filter',
        domain => 'loop-begin', loopRole => 'begin', iterated => 1,
        params => { iterationCount => { type => 'int', default => 60 } },
        paramOrder => ['iterationCount'], passes => [],
    },
    'render/loopEnd' => {
        namespace => 'render', func => 'loopEnd', kind => 'filter',
        domain => 'loop-end', loopRole => 'end', params => {}, paramOrder => [], passes => [],
    },
};

{
    my $plan = compile_dsl(
        "search synth3d, filter3d, render\n"
            . "noise3d().palette3d().render3d().write(o0)\nrender(o0)",
        $typed_effects,
    );
    is_deeply(
        [map { $_->{effect_id} } grep { $_->{kind} eq 'effect' } @{ $plan->{chains}[0]{steps} }],
        ['synth3d/noise3d', 'filter3d/palette3d', 'render/render3d'],
        'compile: typed volume generator/filter/renderer chain',
    );
}

{
    my $plan = compile_dsl(
        "search synth3d, render\n"
            . "noise3d().reactionDiffusion3d(iterationCount: 1).render3d().write(o0)\nrender(o0)",
        $typed_effects,
    );
    is($plan->{chains}[0]{steps}[1]{effect_id}, 'synth3d/reactionDiffusion3d',
        'compile: iterated volume generator can consume an upstream volume');
}

like(
    err_str(sub { compile_dsl("search synth3d\nnoise3d().shape3d().write(o0)", $typed_effects) }),
    qr/Generator synth3d\/shape3d must begin a chain/,
    'compile: ordinary volume generator cannot consume an upstream volume',
);
like(
    err_str(sub { compile_dsl("search synth, filter3d\nsolid().palette3d().write(o0)", $typed_effects) }),
    qr/volume filter filter3d\/palette3d requires a volume input/,
    'compile: volume filter requires a volume',
);
like(
    err_str(sub { compile_dsl("search synth3d\nnoise3d().write(o0)", $typed_effects) }),
    qr/write\(surface\) requires a current image/,
    'compile: volume-only chain cannot be written as an image',
);

{
    my $plan = compile_dsl(
        "search synth, filter, render\n"
            . "solid().loopBegin(iterationCount: 3).blur().loopEnd().write(o0)\nrender(o0)",
        $typed_effects,
    );
    is_deeply(
        [map { $typed_effects->{ $_->{effect_id} }{loopRole} || '' }
            grep { $_->{kind} eq 'effect' } @{ $plan->{chains}[0]{steps} }],
        ['', 'begin', '', 'end'],
        'compile: balanced loop region',
    );
}
like(
    err_str(sub { compile_dsl("search synth, render\nsolid().loopEnd().write(o0)", $typed_effects) }),
    qr/loopEnd has no matching loopBegin/,
    'compile: unmatched loopEnd is rejected',
);
like(
    err_str(sub { compile_dsl("search synth, render\nsolid().loopBegin().write(o0)", $typed_effects) }),
    qr/loopBegin must be closed by loopEnd before write/,
    'compile: open loop cannot cross write',
);
like(
    err_str(sub {
        compile_dsl(
            "search synth, render\nsolid().loopBegin().loopBegin().loopEnd().loopEnd().write(o0)",
            $typed_effects,
        );
    }),
    qr/nested loopBegin regions are not supported/,
    'compile: nested accumulator loops are rejected',
);

# --- render_dsl integration --------------------------------------------------

{
    my $surface = render_dsl("search synth\nsolid(color: #336699).write(o0)\nrender(o0)",
        width => 4, height => 4);
    my @bytes = unpack('C*', $surface->to_rgba8);
    is_deeply([@bytes[0 .. 3]], [0x33, 0x66, 0x99, 0xFF], 'render: solid exact color bytes');
}

{
    my $surface = render_dsl(
        "search synth, filter\nnoise(seed: 3, scaleX: 8, scaleY: 8).vignette().write(o0)\nrender(o0)",
        width => 8, height => 8, seed => 3);
    is($surface->width,  8, 'render: generator+filter chain width');
    is($surface->height, 8, 'render: generator+filter chain height');
}

like(
    err_str(sub {
        render_dsl("search synth, filter\nread(o5).invert().write(o0)\nrender(o0)",
            width => 4, height => 4);
    }),
    qr/Surface o5 has not been written/,
    'render: read of unwritten surface dies'
);

# let value + partial bindings merge into a chain call (python: test_render_let_value_and_partial_bindings)
{
    my $program = "search synth, filter\n"
        . "let amt = 3\n"
        . "let base = noise(scaleX: 7, scaleY: 7)\n"
        . "base(seed: 11).posterize(levels: amt).write(o0)\n"
        . "render(o0)\n";
    my $plan = compile_dsl($program, $effects);
    my $step = $plan->{chains}[0]{steps}[0];
    is($step->{effect_id}, 'synth/noise', 'partial resolves to the bound effect');
    is($step->{params}{seed}, 11, 'call args merge over partial args');
    is($step->{params}{scaleX}, 7, 'partial args survive the merge');
    my $post = $plan->{chains}[0]{steps}[1];
    is($post->{params}{levels}, 3, 'let value binding substitutes into args');
    my $surface = render_dsl($program, width => 8, height => 8, seed => 1);
    is($surface->width, 8, 'let/partial program renders');
}

# arithmetic + vector/array values (python: test_arithmetic_and_array_values_render)
{
    my $plan = compile_dsl(
        "search synth\nnoise(scaleX: 4 * 2, scaleY: 16 / 2, seed: 3).write(o0)\nrender(o0)", $effects);
    my $step = $plan->{chains}[0]{steps}[0];
    is($step->{params}{scaleX}, 8, 'binary arithmetic evaluates');
    is($step->{params}{scaleY}, 8, 'division evaluates');
    my $surface = render_dsl(
        "search synth\nsolid(color: [0.2, 0.4, 0.6]).write(o0)\nrender(o0)",
        width => 2, height => 2);
    my @px = unpack 'C4', $surface->to_rgba8;
    is_deeply([@px[0 .. 2]], [51, 102, 153], 'array color value renders');
    my $alpha_surface = render_dsl(
        "search synth\nsolid(color: [0.2, 0.4, 0.6, 0.3], alpha: 0.8).write(o0)\nrender(o0)",
        width => 2, height => 2);
    is_deeply([unpack 'C4', $alpha_surface->to_rgba8], [41, 82, 122, 204],
        'a four-component DSL color does not consume the separate alpha parameter');
}


# --- statement-order lets (upstream test/dsl-let-order.test.js) --------------

{
    # A chain sees only the lets declared at or before its own statement
    # index; a later let of the same name reassigns it for later chains.
    my $dsl = <<'DSL';
search synth
let x = 10
noise(scaleX: x).write(o0)
let x = 90
noise(scaleX: x).write(o1)
DSL
    my $plan = compile_dsl($dsl, $effects);
    is($plan->{chains}[0]{steps}[0]{params}{scaleX}, 10, 'let: first chain uses the first binding');
    is($plan->{chains}[1]{steps}[0]{params}{scaleX}, 90, 'let: later chain uses the reassigned binding');
}

my $pending_dsl = <<'DSL';
search synth
noise(scaleX: x).write(o0)
let x = 20
DSL
like(
    err_str(sub { compile_dsl($pending_dsl, $effects) }),
    qr/Variable used before assignment: 'x'/,
    'let: a chain reading a let declared by a later statement reports S003',
);

{
    # A let may reference a later let inside its value expression. The value
    # must survive parse-time arithmetic (GAP-060), so the port of
    # test/dsl-let-order.test.js reads the later let through an osc() field.
    my $dsl = <<'DSL';
search synth
let a = osc(type: oscKind.sine, speed: b)
let b = 5
noise(scaleX: a).write(o0)
DSL
    my $plan = compile_dsl($dsl, $effects);
    my $descriptor = $plan->{chains}[0]{steps}[0]{params}{scaleX};
    is($descriptor->{type}, 'Oscillator', 'let: forward reference inside a value expression');
    is($descriptor->{speed}, 5, 'let: the later let resolves inside the call arguments');
}

my $bare_pending_dsl = <<'DSL';
search synth
let a = b
let b = 5
noise(scaleX: a).write(o0)
DSL
like(
    err_str(sub { compile_dsl($bare_pending_dsl, $effects) }),
    qr/Variable used before assignment: 'b'/,
    'let: a bare identifier naming a later let reports S003 at declaration',
);

# A value call may reference a later let in its arguments (upstream
# dsl-let-order.test.js): the pending name resolves lazily at first use, so
# outer's speed field resolves inner's descriptor when noise()'s arguments do.
my $later_let_in_call_args_dsl = <<'DSL';
search synth
let outer = osc(type: oscKind.sine, speed: inner)
let inner = osc(type: oscKind.tri, speed: 2)
noise(scaleX: outer).write(o0)
DSL
{
    my $plan = compile_dsl($later_let_in_call_args_dsl, $effects);
    my $descriptor = $plan->{chains}[0]{steps}[0]{params}{scaleX};
    is($descriptor->{type}, 'Oscillator', 'let: a value call may reference a later let in its arguments');
    is($descriptor->{oscType}, 0, 'let: the outer oscillator keeps its kind');
    is($descriptor->{speed}{type}, 'Oscillator', 'let: the later let resolves inside the call arguments');
    is($descriptor->{speed}{oscType}, 1, 'let: the resolved let keeps its own kind');
    is($descriptor->{speed}{speed}, 2, 'let: the resolved let keeps its own fields');
}

my $cycle_dsl = <<'DSL';
search synth
let a = osc(type: oscKind.sine, speed: b)
let b = osc(type: oscKind.tri, speed: a)
noise(scaleX: a).write(o0)
DSL
like(
    err_str(sub { compile_dsl($cycle_dsl, $effects) }),
    qr/Automation cycle detected: a -> b -> a/,
    'let: a cyclic let set fails with a cycle report',
);

my $unresolved_dsl = <<'DSL';
search synth
let y = x
noise().write(o0)
DSL
like(
    err_str(sub { compile_dsl($unresolved_dsl, $effects) }),
    qr/Variable used before assignment: 'x'/,
    'let: a let whose bare identifier names nothing resolvable reports S003 at declaration',
);

# GAP-060: the parser evaluates arithmetic at parse time and requires numeric
# operands (port of test/dsl-let-order.test.js; the NM_REFERENCE_ROOT leg
# against the reference compiler stays in noisemaker-for-cpu's own suite).
{
    for my $body (
        "let n = 2\nnoise(scaleX: n + 1).write(o0)",
        "let n = 2\nlet m = n + 1\nnoise(scaleX: m).write(o0)",
        "let n = 2\nnoise(scaleX: 1 + n).write(o0)",
        "let n = 2\nnoise(scaleX: -n).write(o0)",
        "noise(scaleX: true + 1).write(o0)",
    ) {
        my $err = eval { compile_dsl("search synth, filter\n$body\nrender(o0)", $effects); 1 } ? '' : $@;
        like($err, qr/Expected number/, "arithmetic refuses: $body");
    }

    my $plan = compile_dsl("search synth\nnoise(scaleX: 2 + 1).write(o0)\nrender(o0)", $effects);
    is($plan->{chains}[0]{steps}[0]{params}{scaleX}, 3, 'literal arithmetic compiles');
    $plan = compile_dsl("search synth\nlet m = 2 * 3 - 1\nnoise(scaleX: m).write(o0)\nrender(o0)", $effects);
    is($plan->{chains}[0]{steps}[0]{params}{scaleX}, 5, 'literal arithmetic resolves through a let');
    $plan = compile_dsl("search synth\nlet n = 2\nnoise(scaleX: +n).write(o0)\nrender(o0)", $effects);
    is($plan->{chains}[0]{steps}[0]{params}{scaleX}, 2, 'unary plus passes the identifier through');
}

done_testing();
