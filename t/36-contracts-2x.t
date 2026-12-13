use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";

use Math::Fractal::Noisemaker::UintMath qw(
    u32 pcg3d float_bits_to_uint
);
use Math::Fractal::Noisemaker::Transpiler::Preprocess qw(
    normalize
    expand_includes_with_deps
    compute_include_digest
);
use Math::Fractal::Noisemaker::DSL qw(compile_dsl);
use Math::Fractal::Noisemaker::Iteration qw(compute_iteration_groups);
use Math::Fractal::Noisemaker::Legacy1x ();
use Math::Fractal::Noisemaker::Renderer qw(render_effect render_dsl meta);
use Math::Fractal::Noisemaker::Surface;

# ---- Integer hash library & fail-closed GLSL #include ----

subtest 'integer hash matches tracked vectors bit for bit' => sub {
    my @hash_u32_cases = (
        [0,          129708002,  0.030199944972991943],
        [1,          2831084092, 0.6591631174087524],
        [42,         1223963391, 0.28497612476348877],
        [1337,       3761346165, 0.8757566213607788],
        [2147483647, 3919530446, 0.9125867486000061],
        [2147483648, 566699590,  0.13194501399993896],
        [3735928559, 1730779506, 0.40297847986221313],
        [4294967295, 3861530882, 0.8990827202796936],
    );
    for my $c (@hash_u32_cases) {
        my $out = Math::Fractal::Noisemaker::UintMath::hash_u32($c->[0]);
        is($out, $c->[1], "hash_u32($c->[0])");
        is(Math::Fractal::Noisemaker::UintMath::hash_to_unorm($out), $c->[2], "hash_to_unorm($out)");
    }

    for my $c (
        [[0, 0], 817759070],
        [[1, 2], 2112726488],
        [[42, 99], 2495159676],
        [[4294967295, 2147483648], 2323923399],
        [[123456, 789012], 731245721],
    ) {
        is(Math::Fractal::Noisemaker::UintMath::hash_uvec2($c->[0]), $c->[1], "hash_uvec2");
    }

    for my $c (
        [[0, 0, 0], 2145236065],
        [[1, 2, 3], 1493219802],
        [[17, 31, 63], 3736070669],
        [[4294967295, 305419896, 2596069104], 2744203245],
    ) {
        is(Math::Fractal::Noisemaker::UintMath::hash_uvec3($c->[0]), $c->[1], "hash_uvec3");
    }

    for my $c (
        [[0, 0, 0, 0], 2368882721],
        [[1, 2, 3, 4], 4257183816],
        [[10, 20, 30, 40], 2443925079],
        [[4294967295, 0, 2147483648, 1], 604163281],
    ) {
        is(Math::Fractal::Noisemaker::UintMath::hash_uvec4($c->[0]), $c->[1], "hash_uvec4");
    }

    for my $c (
        [[0, 0, 0], [2611992518, 2833812075, 1058359340]],
        [[1, 2, 3], [4204755366, 1223881804, 1500469937]],
        [[7, 19, 41], [2746097713, 466482052, 1646601669]],
        [[4294967295, 2147483648, 2147483647], [1742533250, 1239973399, 268536087]],
    ) {
        is_deeply(pcg3d($c->[0]), $c->[1], "pcg3d");
    }

    for my $c (
        [[0, 0], 0, 2145236065],
        [[-1, -1], 1, 1372802765],
        [[-123, 456], 42, 944083597],
        [[1024, -2048], 3735928559, 3714232730],
    ) {
        is(Math::Fractal::Noisemaker::UintMath::cell_hash2($c->[0], $c->[1]), $c->[2], "cell_hash2");
    }

    for my $c (
        [[0, 0, 0], 0, 2368882721],
        [[-1, -2, -3], 7, 2712296320],
        [[15, -31, 63], 99, 1736753617],
    ) {
        is(Math::Fractal::Noisemaker::UintMath::cell_hash3($c->[0], $c->[1]), $c->[2], "cell_hash3");
    }

    for my $c (
        [-2147483648, 2147483648],
        [-42, 4294967254],
        [-1, 4294967295],
        [0, 0],
        [1, 1],
        [12345, 12345],
    ) {
        is(Math::Fractal::Noisemaker::UintMath::seed_u32($c->[0]), $c->[1], "seed_u32");
    }

    for my $c (
        [0, 0, 817759070, 0.19039934873580933, 1044576268],
        [1, 0, 1583546800, 0.3686981797218323, 1052558850],
        [42, 7, 2386313513, 0.5556069016456604, 1057897537],
        [4294967295, 1337, 1924706804, 0.44813066720962524, 1055224162],
    ) {
        is(Math::Fractal::Noisemaker::UintMath::rand_u32($c->[0], $c->[1]), $c->[2], "rand_u32");
        my $f = Math::Fractal::Noisemaker::UintMath::rand_f32($c->[0], $c->[1]);
        is($f, $c->[3], "rand_f32");
        is(float_bits_to_uint($f), $c->[4], "rand_f32 bits");
    }

    for my $c (
        [-2.1, -3, 4294967293],
        [-1.0, -1, 4294967295],
        [-0.01, -1, 4294967295],
        [0.0, 0, 0],
        [3.75, 3, 3],
    ) {
        my $li = Math::Fractal::Noisemaker::UintMath::lattice_i32($c->[0]);
        is($li, $c->[1], "lattice_i32");
        is(u32($li), $c->[2], "lattice_i32 u32");
    }

    for my $c (
        [[0.0, 0.0], [0, 0], 7, 3767225587],
        [[-0.25, 1.75], [-1, 1], 7, 2803433137],
        [[-3.99, -0.01], [-4, -1], 7, 3620266538],
        [[12.5, 0.5], [12, 0], 7, 2006847133],
    ) {
        my $cell = Math::Fractal::Noisemaker::UintMath::lattice_ivec2($c->[0]);
        is_deeply($cell, $c->[1], "lattice_ivec2");
        is(Math::Fractal::Noisemaker::UintMath::cell_hash2($cell, $c->[2]), $c->[3], "lattice_floor2");
    }

    for my $c (
        [[-1.25, 0.5, -0.01], [-2, 0, -1], 99, 1468301898],
        [[3.75, -2.0, 4.99], [3, -2, 4], 99, 2497827351],
        [[0.0, -0.5, 100.25], [0, -1, 100], 99, 747315264],
    ) {
        my $cell = Math::Fractal::Noisemaker::UintMath::lattice_ivec3($c->[0]);
        is_deeply($cell, $c->[1], "lattice_ivec3");
        is(Math::Fractal::Noisemaker::UintMath::cell_hash3($cell, $c->[2]), $c->[3], "lattice_ivec3 hash");
    }
};

subtest 'glsl #include preprocessor expands and fails closed' => sub {
    my $src = <<'GLSL';
#version 300 es
precision highp float;
// #include "shared/missing_line.glsl"
/* #include "shared/missing_block.glsl" */
#include "shared/hash.glsl"
out vec4 fragColor;
void main() {
    uint h = nm_hash_u32(42u);
    fragColor = vec4(nm_hash_to_unorm(h), 0.0, 0.0, 1.0);
}
GLSL

    my $norm = normalize($src);
    like($norm->{source}, qr/uint nm_hash_u32\(uint u\)/, 'shared/hash.glsl expanded from tracked file');
    my $count = () = $norm->{source} =~ /uint nm_hash_u32\(uint u\)/g;
    is($count, 1, 'shared/hash.glsl expanded once');
    unlike($norm->{source}, qr/#include\s+"shared\/hash\.glsl"/, '#include directive removed');

    # Tracked shared/hash.glsl file exists on disk.
    my $hash_path = "$FindBin::Bin/../lib/Math/Fractal/Noisemaker/shaders/shared/hash.glsl";
    ok(-f $hash_path, 'shared/hash.glsl is a real tracked file');

    # nm-include-v1 digest changes when dependency bytes change.
    my ($exp1, $deps1) = expand_includes_with_deps($src);
    ok(exists $deps1->{'shared/hash.glsl'}, 'include dependency recorded');
    my $dig1 = compute_include_digest('test/effect:main', $src, $deps1);
    my ($exp2, $deps2) = expand_includes_with_deps($src, { 'shared/hash.glsl' => "// modified\nfloat f() { return 1.0; }\n" });
    my $dig2 = compute_include_digest('test/effect:main', $src, $deps2);
    isnt($dig1, $dig2, 'nm-include-v1 digest tracks dependency source bytes');

    # Fixed cross-engine nm-include-v1 digest vector (u64be length framing).
    my $vec_entry = "#include \"shared/hash.glsl\"\nvoid main(){}\n";
    my $vec_dep   = "uint h(){return 1u;}\n";
    my ($vexp, $vdeps) = expand_includes_with_deps($vec_entry, { 'shared/hash.glsl' => $vec_dep });
    is(
        compute_include_digest('glsl/main.glsl', $vec_entry, $vdeps),
        'd70f5102b3651409f6b64e5d6c92c6db88333a75576b16ececebbe3824efb5f0',
        'nm-include-v1 digest matches canonical u64be-framed engine vector'
    );

    # Duplicate #include fails with duplicate-include.
    my $dup_ok = eval { normalize("#include \"shared/hash.glsl\"\n#include \"shared/hash.glsl\"\nvoid main() {}\n"); 1 };
    ok(!$dup_ok, 'duplicate #include refused');
    like($@, qr/duplicate-include/, 'duplicate #include error mentions duplicate-include');

    for my $bad (
        "#include \"shared/nonexistent.glsl\"\nvoid main() {}\n",
        "#include \"../shared/hash.glsl\"\nvoid main() {}\n",
        "#include \"other/hash.glsl\"\nvoid main() {}\n",
        "#include <shared/hash.glsl>\nvoid main() {}\n",
        "#include \"shared/hash.glsl\" extra\nvoid main() {}\n",
        "#include \"shared/hash.glsl\" // trailing comment\nvoid main() {}\n",
        "#include \"shared/hash.glsl\" /* trailing block */\nvoid main() {}\n",
    ) {
        my $ok = eval { normalize($bad); 1 };
        ok(!$ok, "refused invalid #include: $bad");
    }

    my $bad_ver_ok = eval {
        normalize("#include \"shared/ver.glsl\"\nvoid main() {}\n", {}, undef, { 'shared/ver.glsl' => "#version 300 es\nfloat x;\n" });
        1;
    };
    ok(!$bad_ver_ok, 'refused #version directive inside included header');

    my $cyclic = {
        'shared/a.glsl' => "#include \"shared/b.glsl\"\n",
        'shared/b.glsl' => "#include \"shared/a.glsl\"\n",
    };
    my $ok = eval { normalize("#include \"shared/a.glsl\"\nvoid main() {}\n", {}, undef, $cyclic); 1 };
    ok(!$ok, 'cyclic #include refused');
};

# ---- Discrete integer rounding, 2^24 refusal, round-before-clamp ----

subtest 'discrete int rounding, 2^24 refusal, and round-before-clamp' => sub {
    is(Math::Fractal::Noisemaker::Renderer::js_round(0.49999999999999994), 0, '0.49999999999999994 -> 0');
    is(Math::Fractal::Noisemaker::Renderer::js_round(0.5), 1, '0.5 -> 1');
    is(Math::Fractal::Noisemaker::Renderer::js_round(-0.5), 0, '-0.5 -> 0');
    is(Math::Fractal::Noisemaker::Renderer::js_round(-0.5000000000000001), -1, '-0.5000000000000001 -> -1');
    is(Math::Fractal::Noisemaker::Renderer::js_round(2.5), 3, '2.5 -> 3');
    is(Math::Fractal::Noisemaker::Renderer::js_round(-2.5), -2, '-2.5 -> -2');
    is(Math::Fractal::Noisemaker::Renderer::js_round(4503599627370495.5), 4503599627370496, '2^52 - 0.5');

    # Round BEFORE clamp.
    is(Math::Fractal::Noisemaker::Renderer::coerce_discrete_int(8.4, min => 1, max => 8, clamp => 1), 8, '8.4 rounds to 8');
    is(Math::Fractal::Noisemaker::Renderer::coerce_discrete_int(8.5, min => 1, max => 8, clamp => 1), 8, '8.5 rounds to 9 clamped to 8');
    is(Math::Fractal::Noisemaker::Renderer::coerce_discrete_int(-2.5, min => -10, max => 10, clamp => 1), -2, '-2.5 -> -2');
    is(Math::Fractal::Noisemaker::Renderer::coerce_discrete_int(2.5, min => -10, max => 10, clamp => 1), 3, '2.5 -> 3');
    is(Math::Fractal::Noisemaker::Renderer::coerce_discrete_int(-0.5, min => -10, max => 10, clamp => 1), 0, '-0.5 -> 0');

    # Boundary acceptance at |round(x)| < 2^24.
    is(Math::Fractal::Noisemaker::Renderer::coerce_discrete_int(16777215), 16777215, '2^24 - 1 ok');
    is(Math::Fractal::Noisemaker::Renderer::coerce_discrete_int(-16777215), -16777215, '-(2^24 - 1) ok');
    is(Math::Fractal::Noisemaker::Renderer::coerce_discrete_int(-16777215.5), -16777215, '-16777215.5 rounds to -16777215 ok');

    # Refusal at |round(x)| >= 2^24 and non-finite.
    my $inf = 9**9**9;
    my $nan = $inf - $inf;
    for my $bad ($nan, $inf, -$inf, 16777216, -16777216, 16777215.5, -16777216.5) {
        my $ok = eval { Math::Fractal::Noisemaker::Renderer::coerce_discrete_int($bad); 1 };
        ok(!$ok, "refused out-of-range/non-finite discrete int: $bad");
    }

    # End-to-end render_effect rounds fractional int parameters and refuses >= 2^24.
    my $r_round = render_effect('synth/noise', { octaves => 2.5 }, undef, width => 2, height => 2);
    my $r_exact = render_effect('synth/noise', { octaves => 3 }, undef, width => 2, height => 2);
    is($r_round->to_rgba8, $r_exact->to_rgba8, 'fractional int octaves 2.5 rounds to 3');

    my $ok_big = eval { render_effect('synth/noise', { seed => 16777216 }, undef, width => 2, height => 2); 1 };
    ok(!$ok_big, 'seed >= 2^24 refused');
};

# ---- shaders pragma at all 3 precisions with isolated immutable 1.x editions ----

subtest 'shaders pragma at all 3 precisions and immutable editions' => sub {
    my $effects = meta()->{effects};

    # Static check: Legacy1x.pm must never reference rolling bundle/.
    open my $lfh, '<:raw', "$FindBin::Bin/../lib/Math/Fractal/Noisemaker/Legacy1x.pm" or die $!;
    local $/;
    my $legacy_src = <$lfh>;
    close $lfh;
    unlike($legacy_src, qr{['"/]bundle['"/]}, 'Legacy1x.pm does not reference rolling bundle/');

    my %expected_releases = (
        '1'       => ['major', '1.5.48',  '8fe30fe6729f520fbb06951d0df7c2b86c2583c2'],
        '1.0'     => ['minor', '1.0.359', 'bd38cd7f91caab0914711022da72b24526640a16'],
        '1.0.353' => ['patch', '1.0.353', '7c1ec2270057f89981b336aebad505fad351bc63'],
    );
    my %editions;
    for my $ver ('1', '1.0', '1.0.353') {
        my ($prec, $exp_ver, $exp_rev) = @{ $expected_releases{$ver} };
        my $ed = Math::Fractal::Noisemaker::Legacy1x::resolve($ver);
        ok(defined $ed, "bundled 1.x edition resolves for $ver");
        is($ed->{resolved_version}, $exp_ver, "resolved version for $ver");
        is($ed->{revision}, $exp_rev, "revision for $ver");
        like($ed->{source_manifest_digest}, qr/\A[0-9a-f]{64}\z/, "source manifest digest for $ver");
        isnt($ed->{effects}{'synth/noise'}, $effects->{'synth/noise'}, "1.x edition isolated from 2.x effects ($ver)");
        $editions{$ver} = $ed;

        my $src = "search synth\nshaders $ver\nnoise(seed: 7).write(o0)\nrender(o0)";
        my $plan = compile_dsl($src, $effects);
        is($plan->{shaders}, $ver, "shaders $ver preserved");
        ok($plan->{legacy_1x}, "legacy_1x true for $ver");
        is($plan->{shaders_edition}{precision}, $prec, "precision for $ver");
        is($plan->{shaders_edition}{resolved_version}, $exp_ver, "plan resolved_version for $ver");

        my $rendered = render_dsl($src, width => 6, height => 6);
        my @bytes = unpack 'C*', $rendered->to_rgba8;
        is(scalar(@bytes), 6 * 6 * 4, "1.x render dimensions for $ver");
        my %uniq = map { $_ => 1 } @bytes;
        ok(scalar(keys %uniq) > 4, "non-trivial 1.x noise render for $ver");
    }

    # Distinct revisions, digests, definitions, and kernels across all 3 bundled editions.
    my %revs = map { $_->{revision} => 1 } values %editions;
    my %digs = map { $_->{source_manifest_digest} => 1 } values %editions;
    my %land_k = map { $_->{kernel_files}{'render/renderLandscape3d:landscape'} => 1 } values %editions;
    is(scalar(keys %revs), 3, '3 distinct revisions');
    is(scalar(keys %digs), 3, '3 distinct source manifest digests');
    is(scalar(keys %land_k), 3, '3 distinct renderLandscape3d kernels');
    isnt(
        $editions{'1.0'}{kernel_files}{'synth3d/heightmap3d:precompute'},
        $editions{'1.0.353'}{kernel_files}{'synth3d/heightmap3d:precompute'},
        'heightmap3d kernel differs between 1.0 and 1.0.353',
    );
    is(
        $editions{'1.0'}{effects}{'render/render3d'}{passes}[0]{inputs}{analyticalGeo},
        'inputGeo',
        'render3d has analyticalGeo in 1.0 (1.0.359)',
    );
    ok(
        !defined $editions{'1'}{effects}{'render/render3d'}{passes}[0]{inputs}{analyticalGeo},
        'render3d omits analyticalGeo in 1 (1.5.48)',
    );

    # Real RGBA pixel differentiation: non-square 16x8 heightmap3d + renderLandscape3d.
    my $terrain_10 = render_dsl(
        "search synth, synth3d, render\nshaders 1.0\nnoise(seed: 3).write(o0)\n"
      . "heightmap3d(heightTex: read(o0), tex: read(o0), volumeSize: x16).renderLandscape3d(zoom: 1.4).write(o1)\nrender(o1)",
        width => 16, height => 8,
    )->to_rgba8;
    my $terrain_10353 = render_dsl(
        "search synth, synth3d, render\nshaders 1.0.353\nnoise(seed: 3).write(o0)\n"
      . "heightmap3d(heightTex: read(o0), tex: read(o0), volumeSize: x16).renderLandscape3d(zoom: 1.4).write(o1)\nrender(o1)",
        width => 16, height => 8,
    )->to_rgba8;
    is(length($terrain_10), 16 * 8 * 4, '1.0 terrain rgba length');
    is(length($terrain_10353), 16 * 8 * 4, '1.0.353 terrain rgba length');
    isnt($terrain_10, $terrain_10353, 'shaders 1.0 (1.0.359) and 1.0.353 render distinct 16x8 landscape pixels');

    # Fail closed on missing/disabled provider or unknown version.
    ok(!eval { compile_dsl("search synth\nshaders 1\nsolid().write(o0)\nrender(o0)", $effects, { legacy_shaders_provider => undef }); 1 },
        'disabled 1.x provider fails closed in compile_dsl');
    ok(!eval { compile_dsl("search synth\nshaders 1.99.999\nsolid().write(o0)\nrender(o0)", $effects); 1 },
        'unknown 1.x version fails closed in compile_dsl');
    ok(!eval { render_dsl("search synth\nshaders 1\nsolid().write(o0)\nrender(o0)", width => 4, height => 4, legacy_shaders_provider => undef); 1 },
        'disabled 1.x provider fails closed in render_dsl');

    my $plan_2x = compile_dsl("search synth\nsolid().write(o0)\nrender(o0)", $effects);
    ok(!defined $plan_2x->{shaders}, '2.x program has undef shaders');
    ok(!$plan_2x->{legacy_1x}, '2.x program has false legacy_1x');

    for my $bad (
        "shaders 1\nsearch synth\nsolid().write(o0)\nrender(o0)",
        "search synth\nshaders 1\nshaders 1.0\nsolid().write(o0)\nrender(o0)",
        "search synth\nsolid().write(o0)\nshaders 1\nrender(o0)",
        "search synth\nshaders 2\nsolid().write(o0)\nrender(o0)",
        "search synth\nshaders 1.0.353.1\nsolid().write(o0)\nrender(o0)",
        "search synth\nshaders 1 .0\nsolid().write(o0)\nrender(o0)",
        "search synth\nshaders 1.0 extra\nsolid().write(o0)\nrender(o0)",
        "search synth\nshaders\n1.0\nsolid().write(o0)\nrender(o0)",
    ) {
        my $ok = eval { compile_dsl($bad, $effects); 1 };
        ok(!$ok, "rejected malformed shaders pragma");
    }

    my %custom = (
        %$effects,
        'synth/shaders' => {
            namespace => 'synth', func => 'shaders', kind => 'generator',
            domain => 'image', params => {}, paramOrder => [], textures => {}, passes => [],
        },
    );
    my $plan_call = compile_dsl("search synth\nshaders().write(o0)\nrender(o0)", \%custom);
    ok(!defined $plan_call->{shaders}, 'shaders() call is not a directive');
    is($plan_call->{chains}[0]{steps}[0]{effect_id}, 'synth/shaders', 'shaders() resolves as effect');
};

# ---- _id: grammar, S010 duplicate warning, dot-form keys, invocation-local host ----

subtest '_id: grammar, S010 duplicate warning, dot-form keys, invocation-local host' => sub {
    my $effects = meta()->{effects};
    my $plan = compile_dsl(
        "search synth, filter\nnoise(_id: \"src1\", seed: 1).invert(_id: \"inv1\").write(o0)\nrender(o0)",
        $effects,
    );
    my $steps = $plan->{chains}[0]{steps};
    is($steps->[0]{element_id}, 'src1', 'element_id on first step');
    is($steps->[1]{element_id}, 'inv1', 'element_id on second step');

    my $renderer = Math::Fractal::Noisemaker::Renderer->new;
    is(Math::Fractal::Noisemaker::Renderer->key_of($steps->[0], 0), 'id_src1@synth.noise', 'key_of uses dot form');
    my $unkeyed = { kind => 'effect', effect_id => 'synth/noise' };
    is(Math::Fractal::Noisemaker::Renderer->key_of($unkeyed, 3), 'node_3', 'key_of without _id');

    my $spec = { textures => { global_ca_state => {} } };
    my $old_keys = $renderer->state_keys_of($unkeyed, 0, $spec);
    my $new_keys = $renderer->state_keys_of({ kind => 'effect', effect_id => 'synth/cellularAutomata', element_id => 'caA' }, 0, $spec);
    is_deeply($old_keys, { global_ca_state => 'node_0_global_ca_state' }, 'state_keys_of unkeyed');
    is_deeply($new_keys, { global_ca_state => 'id_caA@synth.cellularAutomata_global_ca_state' }, 'state_keys_of keyed dot form');
    ok(!$renderer->can('state_buffers'), 'invocation-local host has no persistent state_buffers');
    ok(!$renderer->can('move_state'), 'invocation-local host has no move_state');

    # Duplicate _id emits S010 warning, falls back to positional key, and still compiles.
    my $dup_plan = compile_dsl(
        "search synth, filter\nnoise(_id: \"dup\").invert(_id: \"dup\").write(o0)\nrender(o0)",
        $effects,
    );
    is($dup_plan->{chains}[0]{steps}[0]{element_id}, 'dup', 'first duplicate keeps _id');
    ok(!defined $dup_plan->{chains}[0]{steps}[1]{element_id}, 'second duplicate falls back to positional key');
    my @s010 = grep { ($_->{code} // '') eq 'S010' && ($_->{severity} // '') eq 'warning' } @{ $dup_plan->{diagnostics} || [] };
    is(scalar(@s010), 1, 'duplicate _id emits one S010 warning');

    # Grammar ^[A-Za-z][A-Za-z0-9_]*$: invalid forms fail with S001.
    for my $bad (
        "search synth\nnoise(_id: \"\").write(o0)\nrender(o0)",
        "search synth\nnoise(_id: 42).write(o0)\nrender(o0)",
        "search synth\nnoise(_id: \"_leading\").write(o0)\nrender(o0)",
        "search synth\nnoise(_id: \"9digit\").write(o0)\nrender(o0)",
        "search synth\nnoise(_id: \"bad-dash\").write(o0)\nrender(o0)",
    ) {
        my $ok = eval { compile_dsl($bad, $effects); 1 };
        ok(!$ok, "refused invalid _id: $bad");
        like($@, qr/S001/, 'invalid _id error carries S001');
    }
};

# ---- State scope isolation and cooperatingGroups ----

subtest 'state scope isolation and cooperatingGroups' => sub {
    my $ca2d = meta()->{effects}{'synth/cellularAutomata'};
    my $ca3d = meta()->{effects}{'synth3d/cellularAutomata3d'};
    ok(!defined Math::Fractal::Noisemaker::Iteration::cooperating_group_for($ca2d, 'global_ca_state'), '2d ca no group');
    ok(!defined Math::Fractal::Noisemaker::Iteration::cooperating_group_for($ca3d, 'global_ca_state'), '3d ca no group');
    ok(!Math::Fractal::Noisemaker::Iteration::shared_global_texture($ca2d, 'global_ca_state'), '2d ca isolated');
    ok(!Math::Fractal::Noisemaker::Iteration::shared_global_texture($ca3d, 'global_ca_state'), '3d ca isolated');

    my $writer = {
        textures => { global_custom => {} },
        cooperatingGroups => [
            { group => 'customPair', role => 'owner', resources => { global_custom => 'read-write' } },
        ],
    };
    my $reader = {
        textures => {},
        cooperatingGroups => [
            { group => 'customPair', role => 'consumer', resources => { global_custom => 'read' } },
        ],
    };
    is(Math::Fractal::Noisemaker::Iteration::cooperating_group_for($writer, 'global_custom')->{group}, 'customPair', 'declared owner group');
    is(Math::Fractal::Noisemaker::Iteration::cooperating_group_for($reader, 'global_custom')->{group}, 'customPair', 'declared consumer group');
    ok(Math::Fractal::Noisemaker::Iteration::shared_global_texture($writer, 'global_custom'), 'writer shares customPair');
    ok(Math::Fractal::Noisemaker::Iteration::shared_global_texture($reader, 'global_custom'), 'reader shares customPair');
};

# ---- Inline starters on 2.x vs shaders 1* refusal ----

subtest 'inline starters on 2.x and legacy 1x refusal' => sub {
    my $effects = meta()->{effects};
    my %catalog = (
        %$effects,
        'synth/dualStarter' => {
            namespace => 'synth', func => 'dualStarter', kind => 'generator',
            domain => 'image', starter => 1,
            params => {
                firstTex  => { type => 'surface', default => 'none' },
                secondTex => { type => 'surface', default => 'none' },
            },
            paramOrder => ['firstTex', 'secondTex'],
            textures => {}, passes => [],
        },
        'synth/noInlineStarter' => {
            namespace => 'synth', func => 'noInlineStarter', kind => 'generator',
            domain => 'image', starter => 0,
            params => {}, paramOrder => [], textures => {}, passes => [],
        },
        'mixer/inlineMixer' => {
            namespace => 'mixer', func => 'inlineMixer', kind => 'mixer',
            domain => 'image', starter => 1,
            params => {
                tex => { type => 'surface', default => 'none' },
            },
            paramOrder => ['tex'], textures => {}, passes => [],
        },
    );

    my $plan1 = compile_dsl("search synth\nsolid(color: #ff0000).dualStarter().write(o0)\nrender(o0)", \%catalog);
    my $s1 = $plan1->{chains}[0]{steps}[1];
    ok($s1->{inline_starter}, 'inline_starter flag set');
    is($s1->{surfaces}{firstTex}, '@current', 'incoming image fills first unset surface input');
    ok(!exists $s1->{surfaces}{secondTex}, 'second surface input untouched');

    my $ok_no_inline = eval { compile_dsl("search synth\nsolid().noInlineStarter().write(o0)\nrender(o0)", \%catalog); 1 };
    ok(!$ok_no_inline, 'starter: false generator refused mid-chain even on 2.x');

    my $plan_mixer = compile_dsl("search synth, mixer\nsolid().inlineMixer().write(o0)\nrender(o0)", \%catalog);
    my $sm = $plan_mixer->{chains}[0]{steps}[1];
    ok($sm->{inline_starter}, 'starter: true mixer compiles as inline starter on 2.x');
    is($sm->{surfaces}{tex}, '@current', 'starter: true mixer binds first unset surface input');
    my $ok_mixer_1x = eval { compile_dsl("search synth, mixer\nshaders 1\nsolid().inlineMixer().write(o0)\nrender(o0)", \%catalog); 1 };
    ok(!$ok_mixer_1x, 'shaders 1 rejects starter: true mixer mid-chain');

    my $plan2 = compile_dsl(
        "search synth\nsolid(color: #00ff00).write(o1)\nsolid(color: #ff0000).dualStarter(firstTex: o1).write(o0)\nrender(o0)",
        \%catalog,
    );
    my $s2 = $plan2->{chains}[1]{steps}[1];
    is_deeply($s2->{surfaces}{firstTex}, ['surface', 'o1'], 'authored firstTex preserved');
    is($s2->{surfaces}{secondTex}, '@current', 'incoming image fills second unset surface input');

    my $rendered = render_dsl("search synth\nsolid(color: #ff0000).solid(color: #0000ff).write(o0)\nrender(o0)", width => 4, height => 4);
    is_deeply([unpack 'C4', $rendered->to_rgba8], [0, 0, 255, 255], 'inline starter without surface input replaces chain image');

    for my $ver ('1', '1.0', '1.0.353') {
        my $ok = eval { compile_dsl("search synth\nshaders $ver\nsolid().solid().write(o0)\nrender(o0)", \%catalog); 1 };
        ok(!$ok, "shaders $ver rejects inline starter");
    }
};

# ---- Particle emitter surface forwarding ----

subtest 'particle emitter surfaces forward to downstream behaviors' => sub {
    my $surf_a = Math::Fractal::Noisemaker::Surface->new(4, 4);
    my $surf_b = Math::Fractal::Noisemaker::Surface->new(4, 4);
    my $surf_override = Math::Fractal::Noisemaker::Surface->new(4, 4);
    my $surfaces = { o1 => $surf_a, o2 => $surf_b, o3 => $surf_override };

    my $behavior_def = {
        textures => {},
        params => {
            heightTex  => { type => 'surface', default => 'none', colorModeUniform => 'fieldActive' },
            diffuseTex => { type => 'surface', default => 'none', colorModeUniform => 'diffuseActive' },
        },
    };
    my $emit_step = {
        kind => 'effect', effect_id => 'render/pointsEmit',
        surfaces => { heightTex => ['surface', 'o1'], diffuseTex => ['surface', 'o2'] },
    };
    my $b1 = { kind => 'effect', effect_id => 'points/flow', surfaces => {} };
    my $b2 = { kind => 'effect', effect_id => 'points/flow', surfaces => { heightTex => ['surface', 'o3'] } };
    my $b3 = { kind => 'effect', effect_id => 'points/flow', surfaces => {} };

    my $fwd = Math::Fractal::Noisemaker::Renderer::_particle_forwarded_surfaces($emit_step, undef, $surfaces);
    is($fwd->{heightTex}, $surf_a, 'forwarded heightTex');
    is($fwd->{diffuseTex}, $surf_b, 'forwarded diffuseTex');

    my $in1 = Math::Fractal::Noisemaker::Renderer::_inputs_for_step($b1, undef, $surfaces, undef, $fwd, $behavior_def);
    is($in1->{heightTex}, $surf_a, 'b1 inherits heightTex');
    is($in1->{diffuseTex}, $surf_b, 'b1 inherits diffuseTex');

    my $in2 = Math::Fractal::Noisemaker::Renderer::_inputs_for_step($b2, undef, $surfaces, undef, $fwd, $behavior_def);
    is($in2->{heightTex}, $surf_override, 'b2 explicit override wins');
    is($in2->{diffuseTex}, $surf_b, 'b2 still inherits diffuseTex');

    my $in3 = Math::Fractal::Noisemaker::Renderer::_inputs_for_step($b3, undef, $surfaces, undef, $fwd, $behavior_def);
    is($in3->{heightTex}, $surf_a, 'b3 still sees emitter heightTex');
    is($in3->{diffuseTex}, $surf_b, 'b3 still sees emitter diffuseTex');

    # Compiled DSL precedence: emitter forwarding overrides default: "inputTex",
    # while explicit override and explicit `none` both take precedence.
    my $surf_chain = Math::Fractal::Noisemaker::Surface->new(4, 4);
    my %dsl_catalog = (
        %{ meta()->{effects} },
        'render/testEmit' => {
            namespace => 'render', func => 'testEmit', kind => 'filter', domain => 'image',
            iterated => 1, textures => { global_xyz => {} }, passes => [],
            params => {
                heightTex  => { type => 'surface', default => 'none' },
                diffuseTex => { type => 'surface', default => 'none' },
            },
            paramOrder => ['heightTex', 'diffuseTex'],
        },
        'points/testFlow' => {
            namespace => 'points', func => 'testFlow', kind => 'filter', domain => 'image',
            textures => {}, passes => [],
            params => {
                heightTex  => { type => 'surface', default => 'inputTex' },
                diffuseTex => { type => 'surface', default => 'none' },
            },
            paramOrder => ['heightTex', 'diffuseTex'],
        },
    );
    my $plan = compile_dsl(
        "search synth, render, points\n"
      . "noise(seed: 1).write(o1)\nnoise(seed: 2).write(o2)\nnoise(seed: 3).write(o3)\n"
      . "perlin(seed: 4).testEmit(heightTex: read(o1), diffuseTex: read(o2))"
      . ".testFlow()"
      . ".testFlow(diffuseTex: none)"
      . ".testFlow(heightTex: read(o3))"
      . ".write(o0)\nrender(o0)",
        \%dsl_catalog,
    );
    my $steps = $plan->{chains}[3]{steps};
    my $dsl_fwd = Math::Fractal::Noisemaker::Renderer::_particle_forwarded_surfaces($steps->[1], $surf_chain, $surfaces);
    my $flow_def = $dsl_catalog{'points/testFlow'};

    my $f1 = Math::Fractal::Noisemaker::Renderer::_inputs_for_step($steps->[2], $surf_chain, $surfaces, undef, $dsl_fwd, $flow_def);
    is($f1->{heightTex},  $surf_a, 'forwarded heightTex overrides default: inputTex');
    is($f1->{diffuseTex}, $surf_b, 'forwarded diffuseTex inherited when omitted');

    my $f2 = Math::Fractal::Noisemaker::Renderer::_inputs_for_step($steps->[3], $surf_chain, $surfaces, undef, $dsl_fwd, $flow_def);
    is($f2->{heightTex}, $surf_a, 'omitted heightTex still inherited alongside diffuseTex: none');
    ok(!exists $f2->{diffuseTex}, 'explicit diffuseTex: none blocks emitter forwarding');

    my $f3 = Math::Fractal::Noisemaker::Renderer::_inputs_for_step($steps->[4], $surf_chain, $surfaces, undef, $dsl_fwd, $flow_def);
    is($f3->{heightTex},  $surf_override, 'explicit heightTex: read(o3) wins over emitter');
    is($f3->{diffuseTex}, $surf_b,        'omitted diffuseTex still inherited alongside heightTex override');
};

# ---- Portable v2 admission, pass normalization, and param aliases ----

subtest 'portable v2 admission and param aliases' => sub {
    require Math::Fractal::Noisemaker::Portable;

    my $legacy = { func => 'solid', passes => [] };
    is(Math::Fractal::Noisemaker::Portable::assert_supported_portable_definition($legacy, 'synth/solid'), $legacy, 'legacy admitted');
    my $legacy_with_version = { func => 'solid', version => 1, passes => [] };
    is(
        Math::Fractal::Noisemaker::Portable::assert_supported_portable_definition($legacy_with_version, 'synth/solid_v1'),
        $legacy_with_version,
        'legacy omitting format passes even with unrelated version metadata',
    );

    my $v2 = { format => 'noisemaker-portable-effect', version => 2, passes => { main => { program => 'demo' } } };
    is(Math::Fractal::Noisemaker::Portable::assert_supported_portable_definition($v2, 'synth/v2'), $v2, 'v2 admitted');
    is_deeply(Math::Fractal::Noisemaker::Portable::normalize_passes($v2->{passes}), [{ name => 'main', program => 'demo' }], 'object-keyed passes normalized with key as name');

    for my $bad (
        { format => undef, version => 2 },
        { format => 'noisemaker-portable-effect', version => 1, passes => [] },
        { format => 'other', version => 2 },
        { format => 'noisemaker-portable-effect', version => 0 },
        { format => 'noisemaker-portable-effect', version => 3 },
        { format => 'noisemaker-portable-effect', version => '2x' },
        { format => 'noisemaker-portable-effect', version => 2.5 },
        { format => 'noisemaker-portable-effect', version => JSON::PP::true },
    ) {
        my $ok = eval { Math::Fractal::Noisemaker::Portable::assert_supported_portable_definition($bad, 'synth/bad'); 1 };
        ok(!$ok, 'refused unsupported portable definition');
    }

    my $ok_overlap = {
        format => 'noisemaker-portable-effect', version => 2,
        tiling => 'overlap',
        samplingRadius => {
            max => [
                { px => 4, renderScale => JSON::PP::true },
                { param => 'radius', scale => 1.5, add => 1, min => 0, max => 16, abs => JSON::PP::true, renderScale => JSON::PP::true },
            ],
        },
        loopLevel => 'noise',
        globals => { radius => { type => 'float', default => 2 } },
    };
    is(Math::Fractal::Noisemaker::Portable::assert_supported_portable_definition($ok_overlap, 'user/ok_overlap'), $ok_overlap, 'valid overlap expression admitted');
    my $ok_none = { format => 'noisemaker-portable-effect', version => 2, tiling => 'none', tilingReason => 'stateful', loopLevel => 'exact' };
    is(Math::Fractal::Noisemaker::Portable::assert_supported_portable_definition($ok_none, 'user/ok_none'), $ok_none, 'valid tiling none admitted');

    for my $bad_tiling (
        { tiling => 'seamless' },
        { tiling => 'overlap' },
        { tiling => 'overlap', samplingRadius => 1, tilingReason => 'nope' },
        { tiling => 'overlap', samplingRadius => -1 },
        { tiling => 'overlap', samplingRadius => {} },
        { tiling => 'overlap', globals => { r => { type => 'float' } }, samplingRadius => { px => 2, param => 'r' } },
        { tiling => 'overlap', globals => { r => { type => 'float' } }, samplingRadius => { param => 'missing' } },
        { tiling => 'overlap', globals => { r => { type => 'float' } }, samplingRadius => { param => 'r', min => 5, max => 2 } },
        { tiling => 'overlap', samplingRadius => { max => [] } },
        { tiling => 'exact', samplingRadius => 2 },
        { tiling => 'exact', tilingReason => 'nope' },
        { tiling => 'none' },
        { tiling => 'none', tilingReason => 'stateful', samplingRadius => 1 },
        { samplingRadius => 1 },
        { loopLevel => 'frame' },
    ) {
        my $def = { format => 'noisemaker-portable-effect', version => 2, %$bad_tiling };
        my $ok = eval { Math::Fractal::Noisemaker::Portable::assert_supported_portable_definition($def, 'user/bad_tiling'); 1 };
        ok(!$ok, 'refused invalid tiling/loopLevel definition');
    }
};

subtest 'shaders 1x overlays caller user effects without mutating edition' => sub {
    my $user_fx = {
        namespace => 'user', func => 'customFx', kind => 'filter', domain => 'image',
        format => 'noisemaker-portable-effect', version => 2,
        params => {}, paramOrder => [], textures => {}, passes => [],
    };
    my %caller_effects = ('user/customFx' => $user_fx);
    for my $pragma ('1', '1.0', '1.0.353') {
        my $ed = Math::Fractal::Noisemaker::Legacy1x::resolve($pragma);
        ok(!exists $ed->{effects}{'user/customFx'}, "edition $pragma starts without user/customFx");
        my $plan = compile_dsl(
            "search synth, user\nshaders $pragma\nnoise(seed: 1).customFx().write(o0)\nrender(o0)",
            \%caller_effects,
        );
        ok($plan->{legacy_1x}, "shaders $pragma sets legacy_1x");
        my @eids = map { $_->{effect_id} } grep { $_->{kind} eq 'effect' } @{ $plan->{chains}[0]{steps} };
        is_deeply(\@eids, ['synth/noise', 'user/customFx'], "shaders $pragma overlays caller user effect");
        ok(!exists $ed->{effects}{'user/customFx'}, "shaders $pragma does not mutate cached legacy edition");
    }
};

subtest '2x isolates private particle globals per step instance' => sub {
    my $effects = meta()->{effects};
    my $flow_def = $effects->{'points/flow'};
    my $life_def = $effects->{'points/life'};
    my $pr_def = $effects->{'render/pointsRender'};
    my $loop_begin_def = $effects->{'render/loopBegin'};
    my $loop_end_def = $effects->{'render/loopEnd'};
    my $mesh_render_def = $effects->{'render/meshRender'};

    for my $shared (qw(global_xyz global_vel global_rgba)) {
        ok(Math::Fractal::Noisemaker::Iteration::shared_global_texture($flow_def, $shared, 0), "$shared shared in 2.x (flow)");
    }
    for my $shared (qw(global_xyz global_rgba)) {
        ok(Math::Fractal::Noisemaker::Iteration::shared_global_texture($pr_def, $shared, 0), "$shared shared in 2.x (pointsRender)");
    }
    ok(!Math::Fractal::Noisemaker::Iteration::shared_global_texture($pr_def, 'global_vel', 0),
        'global_vel not declared in 2.x pointsRender cooperatingGroups');
    ok(Math::Fractal::Noisemaker::Iteration::shared_global_texture($loop_begin_def, 'global_accum', 0), 'loopBegin shares global_accum in 2.x');
    ok(Math::Fractal::Noisemaker::Iteration::shared_global_texture($loop_end_def, 'global_accum', 0), 'loopEnd shares global_accum in 2.x');
    ok(!Math::Fractal::Noisemaker::Iteration::shared_global_texture($flow_def, 'global_accum', 0), 'flow does not share global_accum in 2.x');
    ok(Math::Fractal::Noisemaker::Iteration::shared_global_texture($mesh_render_def, 'global_mesh0_positions', 0), 'meshRender shares global_mesh0_positions');
    ok(Math::Fractal::Noisemaker::Iteration::shared_global_texture($mesh_render_def, 'global_mesh0_normals', 0), 'meshRender shares global_mesh0_normals');

    for my $priv (qw(global_flow_base_color global_life_data global_points_trail)) {
        ok(!Math::Fractal::Noisemaker::Iteration::shared_global_texture($flow_def, $priv, 0), "$priv isolated in 2.x (flow)");
        ok(!Math::Fractal::Noisemaker::Iteration::shared_global_texture($life_def, $priv, 0), "$priv isolated in 2.x (life)");
        ok(!Math::Fractal::Noisemaker::Iteration::shared_global_texture($pr_def, $priv, 0), "$priv isolated in 2.x (pointsRender)");
        ok(Math::Fractal::Noisemaker::Iteration::shared_global_texture($flow_def, $priv, 1), "$priv shared in legacy 1.x");
    }

    # Admitted Portable v2 user definition without cooperatingGroups must NOT share by coincidental name.
    my $user_v2_no_groups = Math::Fractal::Noisemaker::Portable::assert_supported_portable_definition(
        {
            id => 'user/first', namespace => 'user', func => 'first',
            format => 'noisemaker-portable-effect', version => 2,
            textures => { global_accum => { width => 'screen', height => 'screen' } },
        },
        'user/first',
    );
    for my $name (qw(global_accum global_xyz global_mesh0_positions)) {
        ok(!Math::Fractal::Noisemaker::Iteration::shared_global_texture($user_v2_no_groups, $name, 0),
            "admitted v2 user effect without cooperatingGroups isolates $name");
    }
    my $user_v2_empty = { %$user_v2_no_groups, cooperatingGroups => [] };
    ok(!Math::Fractal::Noisemaker::Iteration::shared_global_texture($user_v2_empty, 'global_accum', 0),
        'explicit empty cooperatingGroups isolates global_accum');
    my $user_v2_explicit = {
        %$user_v2_no_groups,
        cooperatingGroups => [{ group => 'loop', role => 'writer', resources => { global_accum => 'write' } }],
    };
    ok(Math::Fractal::Noisemaker::Iteration::shared_global_texture($user_v2_explicit, 'global_accum', 0),
        'explicit cooperatingGroups shares declared global_accum');
    ok(!Math::Fractal::Noisemaker::Iteration::shared_global_texture($user_v2_explicit, 'global_xyz', 0),
        'explicit cooperatingGroups isolates undeclared global_xyz');

    # Native 2.x metadata definitions and unrelated namespaces never infer legacy groups.
    for my $non_inferred (
        { namespace => 'filter', func => 'custom', textures => { global_accum => {} } },
        { namespace => 'render', func => 'v2Loop', loopRole => 'begin', format => 'noisemaker-portable-effect', version => 2 },
        { namespace => 'points', func => 'v2Flow', tiling => 'none', tilingReason => 'stateful' },
        { namespace => 'render', func => 'v2Render', loopLevel => 'noise' },
    ) {
        ok(!Math::Fractal::Noisemaker::Iteration::shared_global_texture($non_inferred, 'global_accum', 0), 'non-inferred isolates global_accum');
        ok(!Math::Fractal::Noisemaker::Iteration::shared_global_texture($non_inferred, 'global_xyz', 0), 'non-inferred isolates global_xyz');
    }

    # Direct runtime storage & scratch isolation check on real flow / pointsRender definitions:
    my $s_xyz = Math::Fractal::Noisemaker::Surface->new(2, 2);
    my $s_base1 = Math::Fractal::Noisemaker::Surface->new(2, 2);
    my $s_base2 = Math::Fractal::Noisemaker::Surface->new(2, 2);
    my $s_trail1 = Math::Fractal::Noisemaker::Surface->new(4, 4);
    my $s_trail2 = Math::Fractal::Noisemaker::Surface->new(4, 4);
    my %group_res;
    my $st_flow1 = { effect_id => 'points/flow', eff => $flow_def, params => { stateSize => 2 }, attachments => {} };
    my $st_flow2 = { effect_id => 'points/flow', eff => $flow_def, params => { stateSize => 2 }, attachments => {} };
    my $st_pr1   = { effect_id => 'render/pointsRender', eff => $pr_def, params => { stateSize => 2 }, attachments => {} };
    my $st_pr2   = { effect_id => 'render/pointsRender', eff => $pr_def, params => { stateSize => 2 }, attachments => {} };

    Math::Fractal::Noisemaker::Renderer::_ensure_iteration_scratch($st_flow1, {}, 4, 4);
    Math::Fractal::Noisemaker::Renderer::_ensure_iteration_scratch($st_flow2, {}, 4, 4);
    Math::Fractal::Noisemaker::Renderer::_ensure_iteration_scratch($st_pr1, {}, 4, 4);
    Math::Fractal::Noisemaker::Renderer::_ensure_iteration_scratch($st_pr2, {}, 4, 4);
    ok(defined $st_flow1->{attachments}{global_flow_base_color}, 'flow#1 pre-allocates private global_flow_base_color');
    ok(defined $st_flow2->{attachments}{global_flow_base_color}, 'flow#2 pre-allocates private global_flow_base_color');
    isnt("$st_flow1->{attachments}{global_flow_base_color}", "$st_flow2->{attachments}{global_flow_base_color}",
        'flow#1 and flow#2 hold distinct global_flow_base_color surfaces');
    ok(defined $st_pr1->{attachments}{global_points_trail}, 'pointsRender#1 pre-allocates private global_points_trail');
    ok(defined $st_pr2->{attachments}{global_points_trail}, 'pointsRender#2 pre-allocates private global_points_trail');
    isnt("$st_pr1->{attachments}{global_points_trail}", "$st_pr2->{attachments}{global_points_trail}",
        'pointsRender#1 and pointsRender#2 hold distinct global_points_trail surfaces');

    Math::Fractal::Noisemaker::Renderer::_store_output('global_xyz', $s_xyz, $st_flow1, \%group_res);
    Math::Fractal::Noisemaker::Renderer::_store_output('global_flow_base_color', $s_base1, $st_flow1, \%group_res);
    Math::Fractal::Noisemaker::Renderer::_store_output('global_flow_base_color', $s_base2, $st_flow2, \%group_res);
    Math::Fractal::Noisemaker::Renderer::_store_output('global_points_trail', $s_trail1, $st_pr1, \%group_res);
    Math::Fractal::Noisemaker::Renderer::_store_output('global_points_trail', $s_trail2, $st_pr2, \%group_res);

    is($group_res{global_xyz}, $s_xyz, 'shared global_xyz routes to group_resources');
    ok(!exists $group_res{global_flow_base_color}, 'private global_flow_base_color stays out of group_resources');
    ok(!exists $group_res{global_points_trail}, 'private global_points_trail stays out of group_resources');
    is($st_flow1->{attachments}{global_flow_base_color}, $s_base1, 'flow#1 keeps its own global_flow_base_color');
    is($st_flow2->{attachments}{global_flow_base_color}, $s_base2, 'flow#2 keeps its own global_flow_base_color');
    is($st_pr1->{attachments}{global_points_trail}, $s_trail1, 'pointsRender#1 keeps its own global_points_trail');
    is($st_pr2->{attachments}{global_points_trail}, $s_trail2, 'pointsRender#2 keeps its own global_points_trail');

    # End-to-end _run_state_once spy on a real 2.x particle chain (noise -> pointsEmit -> flow -> flow):
    my @seen_steps;
    my $orig_step = \&Math::Fractal::Noisemaker::Renderer::_run_state_once;
    {
        no warnings 'redefine';
        local *Math::Fractal::Noisemaker::Renderer::_run_state_once = sub {
            my ($state, $inputs, $states, $group_resources, %opt) = @_;
            my $res = $orig_step->($state, $inputs, $states, $group_resources, %opt);
            push @seen_steps, {
                effect_id => $state->{effect_id},
                base      => defined $state->{attachments}{global_flow_base_color} ? "$state->{attachments}{global_flow_base_color}" : undef,
                group_has_base => exists $group_resources->{global_flow_base_color} ? 1 : 0,
                group_has_xyz  => exists $group_resources->{global_xyz} ? 1 : 0,
            } if $opt{iterated};
            return $res;
        };
        my $out = render_dsl(
            "search synth, render, points\n"
          . "noise(seed: 1, speed: 0).pointsEmit(stateSize: 64, iterationCount: 1).flow().flow().write(o0)\nrender(o0)",
            width => 4, height => 4, seed => 1, time => 0.0,
        );
        is($out->width, 4, 'rendered width');
    }
    is(scalar(@seen_steps), 3, '1 frame x 3 particle steps (pointsEmit, flow#1, flow#2)');
    ok($seen_steps[1]{group_has_xyz} && $seen_steps[2]{group_has_xyz}, 'both flow steps see shared global_xyz');
    ok(!$seen_steps[1]{group_has_base} && !$seen_steps[2]{group_has_base}, 'global_flow_base_color never enters group_resources');
    ok(defined $seen_steps[1]{base} && defined $seen_steps[2]{base}, 'both flow steps produce private global_flow_base_color');
    isnt($seen_steps[1]{base}, $seen_steps[2]{base}, 'flow#1 and flow#2 keep distinct global_flow_base_color surfaces');
};

subtest '2.x migration directive, program camera, bound vec3 osc, fixed-step time, and MV1 moves' => sub {
    my $effects = meta()->{effects};

    # migration directive
    my $mplan = compile_dsl("search synth\nmigration 2\nsolid().write(o0)\nrender(o0)", $effects);
    is($mplan->{migration}, 2, 'migration directive captured on compiled plan');
    ok(!eval { compile_dsl("search synth\nmigration 1\nmigration 2\nsolid().write(o0)\nrender(o0)", $effects); 1 },
        'duplicate migration directive rejected');
    ok(!eval { compile_dsl("search synth\nmigration 0\nsolid().write(o0)\nrender(o0)", $effects); 1 },
        'migration 0 rejected');

    # program camera() statement and ViewContext evaluation
    my $cplan = compile_dsl(
        "search synth3d, render\ncamera(pos: vec3(0, 1, 4), target: vec3(0, 0, 0), fov: 45)\n"
      . "noise3d(volumeSize: x16).render3d().write(o0)\nrender(o0)",
        $effects,
    );
    is($cplan->{camera}{source}, 'statement', 'camera source is statement');
    is_deeply($cplan->{camera}{fields}{pos}, [0, 1, 4], 'camera pos vec3');
    is($cplan->{camera}{fields}{fov}, 45, 'camera fov');
    ok(!eval { compile_dsl("search synth\ncamera(position: vec3(0, 1, 4))\nsolid().write(o0)\nrender(o0)", $effects); 1 },
        'camera() rejects unknown keyword position');
    my $c_surf = render_dsl(
        "search synth3d, render\ncamera(pos: vec3(0, 1, 4), target: vec3(0, 0, 0), fov: 45)\n"
      . "noise3d(volumeSize: 2).render3d().write(o0)\nrender(o0)",
        width => 4, height => 4, seed => 1, time => 0.25,
    );
    is($c_surf->width, 4, 'camera() program renders cleanly');

    # bound vec3(..., osc(), ...)
    my $vplan = compile_dsl(
        "search synth, render\nsolid().pointsEmit(stateSize: 64, iterationCount: 1).pointsRender(rotation: vec3(osc(min: 0, max: 90), 0, 0), iterationCount: 1).write(o0)\nrender(o0)",
        $effects,
    );
    my $rot = $vplan->{chains}[0]{steps}[2]{params}{rotation};
    ok(Math::Fractal::Noisemaker::Automation::is_bound_vector($rot), 'bound vec3 with osc() component compiled');
    my $resolved = Math::Fractal::Noisemaker::Automation::resolve_automation_uniform(
        $rot, 0.25, { type => 'vec3', min => 0, max => 360 },
    );
    is(scalar(@$resolved), 3, 'bound vec3 resolves to 3-element numeric vector');
    cmp_ok($resolved->[0], '>=', 0, 'bound vec3 osc component resolved in range');

    # fixed-step iteration_time (2.x vs legacy 1.x)
    my $t_2x = Math::Fractal::Noisemaker::Iteration::iteration_time(0.25, 3, 0);
    my $t_1x = Math::Fractal::Noisemaker::Iteration::iteration_time(0.25, 3, 1);
    cmp_ok(abs($t_2x - (0.25 - 3 / 600)), '<', 1e-12, '2.x iteration_time uses fixed 1/600 step');
    cmp_ok(abs($t_1x - (0.25 - 3 / 600)), '<', 1e-12, 'legacy 1.x iteration_time wraps onto [0,1)');
    my $t_wrap = Math::Fractal::Noisemaker::Iteration::iteration_time(0.0, 1, 0);
    cmp_ok(abs($t_wrap - (1 - 1 / 600)), '<', 1e-12, 'iteration_time wraps negative offsets onto [0,1)');

    # MV1 moved IDs live in filter/* and mixer/* in 2.x; legacy classicNoisedeck/* live in shaders 1
    for my $moved (qw(filter/cellRefract filter/kaleido filter/refract mixer/coalesce mixer/composite)) {
        ok(exists $effects->{$moved}, "MV1 canonical 2.x id present: $moved");
    }
    for my $old (qw(classicNoisedeck/cellRefract classicNoisedeck/kaleido classicNoisedeck/refract classicNoisedeck/coalesce classicNoisedeck/composite)) {
        ok(!exists $effects->{$old}, "MV1 legacy classicNoisedeck id absent from 2.x bundle: $old");
    }
    my $ed1 = Math::Fractal::Noisemaker::Legacy1x::resolve('1');
    for my $old (qw(classicNoisedeck/cellRefract classicNoisedeck/kaleido classicNoisedeck/refract classicNoisedeck/coalesce classicNoisedeck/composite)) {
        ok(exists $ed1->{effects}{$old}, "MV1 legacy classicNoisedeck id preserved under shaders 1: $old");
    }
};

done_testing;
