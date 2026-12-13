package Math::Fractal::Noisemaker::Transpiler::Preprocess;

# GLSL preprocessing + light normalization (pure Perl).
#
# Reproduces the parts of the reference pipeline that matter for codegen:
#   - strip #version / #extension / #pragma / #line
#   - object-like #define expansion
#   - #ifdef/#ifndef/#if/#elif/#else/#endif: static conditions are evaluated;
#     conditions on a RUNTIME define are lowered into real GLSL if/else fed by
#     a uniform of that name (or, at global scope, include-all-branches — the
#     transpiled functions are uniquely named and dispatched at runtime)
#   - capture `out vec4 X;` -> global `vec4 X;` + record X in outputs
#   - capture `in vecN Y;` varyings (dropped; codegen maps them to ctx uv)

use strict;
use warnings;
use Digest::SHA ();
use Encode ();
use Exporter 'import';
use File::Basename ();
use File::Spec ();

our @EXPORT_OK = qw(normalize expand_includes expand_includes_with_deps compute_include_digest);

sub _shared_shader_path {
    my ($rel) = @_;
    return File::Spec->catfile(File::Basename::dirname(__FILE__), '..', 'shaders', split m{/}, $rel);
}

sub _read_shared_file {
    my ($path, $roots) = @_;
    my @candidates;
    if (ref $roots eq 'ARRAY') {
        for my $root (@$roots) {
            next unless defined $root && $root ne '';
            push @candidates, File::Spec->catfile($root, 'shaders', split m{/}, $path);
            push @candidates, File::Spec->catfile($root, split m{/}, $path);
        }
    }
    push @candidates, _shared_shader_path($path);
    for my $cand (@candidates) {
        next unless -f $cand;
        open my $fh, '<:raw', $cand or next;
        local $/;
        my $raw = <$fh>;
        close $fh;
        return Encode::decode('UTF-8', $raw);
    }
    return undef;
}

sub _normalize_include_path {
    my ($raw_path) = @_;
    if (!defined $raw_path || $raw_path eq '' || $raw_path =~ m{\A/} || index($raw_path, '\\') >= 0) {
        die "Invalid #include path: '$raw_path'\n";
    }
    my @parts = split m{/}, $raw_path, -1;
    for my $part (@parts) {
        die "Invalid #include path: '$raw_path'\n"
            if $part eq '' || $part eq '.' || $part eq '..';
    }
    if ($parts[0] ne 'shared' || @parts < 2 || $raw_path !~ /\.glsl\z/) {
        die "Unsupported #include target: '$raw_path'\n";
    }
    return join('/', @parts);
}

sub _resolve_include {
    my ($path, $includes, $roots) = @_;
    if (ref $includes eq 'CODE') {
        my $resolved = $includes->($path);
        return $resolved if defined $resolved;
    }
    elsif (ref $includes eq 'HASH' && exists $includes->{$path}) {
        return $includes->{$path};
    }
    return _read_shared_file($path, $roots);
}

sub _assert_no_version_in_header {
    my ($source, $target) = @_;
    my $in_block = 0;
    for my $line (split /\n/, $source, -1) {
        my $active = '';
        my $i = 0;
        my $n = length($line);
        while ($i < $n) {
            my $two = substr($line, $i, 2);
            if ($in_block) {
                if ($two eq '*/') { $in_block = 0; $i += 2; }
                else { $i += 1; }
            }
            elsif ($two eq '//') { last; }
            elsif ($two eq '/*') { $in_block = 1; $i += 2; }
            else { $active .= substr($line, $i, 1); $i += 1; }
        }
        if ($active =~ /\A[ \t]*#\s*version\b/) {
            die "Included shader '$target' must not contain a #version directive\n";
        }
    }
}

sub _u64be_frame {
    my ($bytes) = @_;
    my $len = length($bytes);
    my $hi = int($len / 4294967296);
    my $lo = $len - ($hi * 4294967296);
    return pack('NN', $hi, $lo) . $bytes;
}

sub compute_include_digest {
    my ($key, $entry_source, $deps) = @_;
    my $sha = Digest::SHA->new(256);
    $sha->add("nm-include-v1\0");
    $sha->add(_u64be_frame(Encode::encode('UTF-8', $key)));
    $sha->add(_u64be_frame(Encode::encode('UTF-8', $entry_source)));
    my @sorted = sort { $a->[0] cmp $b->[0] }
        map { [ Encode::encode('UTF-8', $_), $_ ] } keys %{ $deps || {} };
    for my $entry (@sorted) {
        $sha->add(_u64be_frame($entry->[0]));
        $sha->add(_u64be_frame(Encode::encode('UTF-8', $deps->{$entry->[1]})));
    }
    return $sha->hexdigest;
}

sub expand_includes_with_deps {
    my ($source, $includes, $roots, $stack, $included, $deps) = @_;
    $stack ||= [];
    $included ||= {};
    $deps ||= {};
    my @out;
    my $in_block_comment = 0;
    for my $raw_line (split /\n/, $source, -1) {
        (my $line = $raw_line) =~ s/\r\z//;
        if (!$in_block_comment && $line =~ /\A[ \t]*#\s*include(?:\z|[\s<"])/) {
            if ($line !~ /\A[ \t]*#\s*include[ \t]+"([^"]+)"[ \t]*\z/) {
                die "Malformed #include directive: $line\n";
            }
            my $target = _normalize_include_path($1);
            if (grep { $_ eq $target } @$stack) {
                die "Cyclic #include detected: " . join(' -> ', @$stack, $target) . "\n";
            }
            if ($included->{$target}) {
                die "duplicate-include: '#include \"$target\"' included more than once\n";
            }
            my $resolved = _resolve_include($target, $includes, $roots);
            die "Missing #include target: '$target'\n" unless defined $resolved;
            _assert_no_version_in_header($resolved, $target);
            $included->{$target} = 1;
            $deps->{$target} = $resolved;
            my ($nested) = expand_includes_with_deps($resolved, $includes, $roots, [@$stack, $target], $included, $deps);
            push @out, $nested;
            next;
        }
        my $i = 0;
        my $n = length($line);
        while ($i < $n) {
            my $two = substr($line, $i, 2);
            if ($in_block_comment) {
                if ($two eq '*/') {
                    $in_block_comment = 0;
                    $i += 2;
                }
                else {
                    $i += 1;
                }
            }
            elsif ($two eq '//') {
                last;
            }
            elsif ($two eq '/*') {
                $in_block_comment = 1;
                $i += 2;
            }
            else {
                $i += 1;
            }
        }
        push @out, $raw_line;
    }
    return (join("\n", @out), $deps);
}

sub expand_includes {
    my ($source, $includes, $roots) = @_;
    my ($expanded) = expand_includes_with_deps($source, $includes, $roots);
    return $expanded;
}

# Remove block and line comments before preprocessing (a // comment trailing
# a #define value would otherwise be captured into the macro).
sub _strip_comments {
    my ($source) = @_;
    $source =~ s{/\*.*?\*/}{ }gs;
    $source =~ s{//[^\n]*}{}g;
    return $source;
}

sub _canonical_compatibility {
    my ($source, $canonical_key) = @_;
    # Two different pinned `uint hash_uint(uint)` bodies share one name.
    # noisemaker-for-cpu 5b686a4 routes them by BODY (compile-glsl
    # lowerUnsignedJavaScript): the murmur finalizer (7feb352d/846ca68b) keeps
    # stdlib.hashUint, the LCG-seeded mix (747796405; pointsEmit init, the
    # points/* agents, flow3d) goes to stdlib.hashUintLcg. hash_uint routes by
    # name in the codegen, so give the LCG body its own name.
    if ($source =~ /\buint\s+hash_uint\s*\(\s*uint\b/ && $source !~ /7feb352d|846ca68b/
        && index($source, '747796405') >= 0) {
        $source =~ s/\bhash_uint\s*\(/hash_uint_lcg(/g;
    }
    $source =~ s{\bmod\(\s*([A-Za-z_]\w*(?:\.[xyzw]{1,4})?)\s*\+\s*1\.0\s*,\s*2\.0\s*\)\s*-\s*1\.0\b}{($1 - 2.0 * floor(($1 + 1.0) * 0.5))}g;
    $source =~ s{\Qreturn fract((p3.x + p3.y) * p3.z);\E}{return fract(float(float(p3.x + p3.y) * p3.z));}g;
    $source =~ s{\Qreturn fract((p3.xx + p3.yz) * p3.zy);\E}{return fract(vec2(float(float(p3.x + p3.y) * p3.z), float(float(p3.x + p3.z) * p3.y)));}g;
    if (defined $canonical_key && $canonical_key eq 'filter/extrude:extrude') {
        my $scale = ($source =~ s{\Qfloat s = 1.0 + h * (depth / 100.0) * 0.4;\E}{float s = float(1.0 + h * (depth / 100.0) * 0.4);}g);
        my $face = ($source =~ s{\Qbool topHit = all(lessThanEqual(abs(P - faceCenter), faceHalf));\E}{bool topHit = all(lessThanEqual(abs((P - imgCenter) - (cellC - imgCenter) * s), faceHalf));}g);
        die "extrude canonical block-face pattern changed\n" unless $scale == 1 && $face == 1;
    }
    if (defined $canonical_key && $canonical_key eq 'filter/strokes:stkSmear') {
        my $pigment = ($source =~ s{\QpigmentSum += srcSample(centerUV).rgb * mark;\E}{pigmentSum += vec3(srcSample(centerUV).rgb * mark);}g);
        die "strokes canonical pigment pattern changed\n" unless $pigment == 1;
        # Vector declarations in the canonical kernel store binary results
        # in Float32Array lanes before later expressions consume them.
        my $vectors = ($source =~ s{\bvec2\s+(u|px|cell|jitter|center|delta|centerGlobal|centerUV|p|sampP|sampN|uv|gc)\s*=\s*([^;]+);}{vec2 $1 = vec2($2);}g);
        die "strokes canonical vector declarations changed\n" unless $vectors == 15;
    }
    if (defined $canonical_key && $canonical_key eq 'points/physical:agent' && index($source, 'float noise2D(') >= 0) {
        my $lattice_uint = 'uint n = uint(i.x) + uint(i.y) * 57u;';
        my $lattice_int  = 'int n = int(i.x) + int(i.y) * 57;';
        my $lattice = index($source, $lattice_uint) >= 0 ? $lattice_uint
                    : index($source, $lattice_int)  >= 0 ? $lattice_int
                    : undef;
        die "points/physical canonical noise lattice pattern changed\n" unless defined $lattice;
        my $clamped = "i = max(i, vec2(0.0));\n    $lattice";
        if (index($source, $clamped) < 0) {
            $source =~ s{\Q$lattice\E}{$clamped};
        }
    }
    if (defined $canonical_key && $canonical_key eq 'filter/chrome:chrome' && index($source, 'vec2 dirPx =') >= 0) {
        my $ratio = 'mix(1.0, 16.0, smoothness / 100.0)';
        my $rewritten = ($source =~ s{\Q$ratio\E}{mix(1.0, 16.0, float(float(smoothness) * float(1.0 / 100.0)))}g);
        die "filter/chrome blur radius source changed\n"
            unless $rewritten == 1 || index($source, 'float(float(smoothness) * float(1.0 / 100.0))') >= 0;
    }
    if (defined $canonical_key && $canonical_key eq 'filter/rotate:rotate') {
        my $rad = 'rotate2D(-angle * TAU / 360.0)';
        my $rewritten = ($source =~ s{\Q$rad\E}{rotate2D(float(-angle * float(TAU * float(1.0 / 360.0))))}g);
        die "filter/rotate angle expression changed\n"
            unless $rewritten == 1 || index($source, 'rotate2D(float(-angle * float(TAU * float(1.0 / 360.0))))') >= 0;
    }
    if (defined $canonical_key && $canonical_key eq 'synth/noise:noise') {
        my $simplex_x0      = 'vec2 x0 = uv - i + dot(i, C.xx);';
        my $periodic_legacy = 'return map(cos(p * 6.28318530718), -1.0, 1.0, 0.0, 1.0);';
        my $periodic_fma    = 'return cos(p * 6.28318530718) * 0.5 + 0.5;';
        my $periodic_tau    = 'return cos(p * TAU) * 0.5 + 0.5;';
        my ($periodic_src, $periodic_dst);
        if (index($source, $periodic_legacy) >= 0) {
            $periodic_src = $periodic_legacy;
            $periodic_dst = 'return map(cos(float(p * 6.28318530718)), -1.0, 1.0, 0.0, 1.0);';
        }
        elsif (index($source, $periodic_fma) >= 0) {
            $periodic_src = $periodic_fma;
            $periodic_dst = 'return cos(float(p * 6.28318530718)) * 0.5 + 0.5;';
        }
        elsif (index($source, $periodic_tau) >= 0) {
            $periodic_src = $periodic_tau;
            $periodic_dst = 'return cos(float(p * 6.28318530718)) * 0.5 + 0.5;';
        }
        my $octave = join("\n",
            'vec3 generate_octave(vec2 st, vec2 freq, float s, float blend, float layer) {',
            '    vec3 color = vec3(0.0);',
            '    color.r = value(st, freq, s, blend);',
            '    color.g = value(st, freq, s + 10.0, blend);',
            '    color.b = value(st, freq, s + 20.0, blend);',
            '    return color;',
            '}',
        );
        my $simplex_uv = "    vec2 uv = st * freq;\n    uv.x += s;";
        my ($simplex_body)     = $source =~ /(float simplexValue\(vec2 st, vec2 freq, float s, float blend\) \{.*?\n\})/s;
        my ($simplex_raw_body) = $source =~ /(float simplexRaw\(vec2 st, vec2 freq, float s\) \{.*?\n\})/s;
        my $legacy_simplex = defined($simplex_body)
            && index($simplex_body, $simplex_x0) >= 0 && index($simplex_body, $simplex_uv) >= 0;
        my $raw_simplex = defined($simplex_raw_body)
            && index($simplex_raw_body, $simplex_x0) >= 0 && index($simplex_raw_body, $simplex_uv) >= 0
            && defined($simplex_body);
        if (index($source, 'simplexValueWithUvX(') < 0) {
            if ((!$legacy_simplex && !$raw_simplex) || !defined($periodic_src) || index($source, $octave) < 0) {
                die "synth/noise simplex/octave source changed\n";
            }
            if ($legacy_simplex) {
                my $with_uvx = $simplex_body;
                $with_uvx =~ s/\Qfloat simplexValue(vec2 st, vec2 freq, float s, float blend) {\E/float simplexValueWithUvX(vec2 st, vec2 freq, float uvX, float blend) {/;
                $with_uvx =~ s/\Q$simplex_uv\E/    vec2 uv = vec2(uvX, float(st.y * freq.y));/;
                $with_uvx =~ s/\Q$simplex_x0\E/vec2 x0 = vec2(float(uv.x - i.x), float(uv.y - i.y)) + dot(i, C.xx);/;
                my $wrapper = "float simplexValue(vec2 st, vec2 freq, float s, float blend) {\n"
                    . "    return simplexValueWithUvX(st, freq, float(float(st.x * freq.x) + s), blend);\n"
                    . "}";
                $source =~ s/\Q$simplex_body\E/$with_uvx\n$wrapper/;
            }
            else {
                my $with_uvx = $simplex_raw_body;
                $with_uvx =~ s/\Qfloat simplexRaw(vec2 st, vec2 freq, float s) {\E/float simplexRawWithUvX(vec2 st, vec2 freq, float uvX) {/;
                $with_uvx =~ s/\Q$simplex_uv\E/    vec2 uv = vec2(uvX, float(st.y * freq.y));/;
                $with_uvx =~ s/\Q$simplex_x0\E/vec2 x0 = vec2(float(uv.x - i.x), float(uv.y - i.y)) + dot(i, C.xx);/;
                my $wrapper = "float simplexRaw(vec2 st, vec2 freq, float s) {\n"
                    . "    return simplexRawWithUvX(st, freq, float(float(st.x * freq.x) + s));\n"
                    . "}\n"
                    . "float simplexValueWithUvX(vec2 st, vec2 freq, float uvX, float blend) {\n"
                    . "    return periodicFunction(map(simplexRawWithUvX(st, freq, uvX), -1.0, 1.0, 0.0, 1.0) - blend);\n"
                    . "}";
                $source =~ s/\Q$simplex_raw_body\E/$with_uvx\n$wrapper/;
                my $layer = "        vec3 layer = vec3(\n"
                    . "            simplexRaw(st, baseFreq, octSeed),\n"
                    . "            simplexRaw(st, baseFreq, octSeed + 10.0),\n"
                    . "            simplexRaw(st, baseFreq, octSeed + 20.0)\n"
                    . "        );";
                if (index($source, 'vec3 multires(') >= 0 && index($source, $layer) < 0) {
                    die "synth/noise raw octave source changed\n";
                }
                my $layer_new = "        float baseX = float(float(st.x * baseFreq.x) + octSeed);\n"
                    . "        vec3 layer = vec3(\n"
                    . "            simplexRawWithUvX(st, baseFreq, baseX),\n"
                    . "            simplexRawWithUvX(st, baseFreq, float(baseX + 10.0)),\n"
                    . "            simplexRawWithUvX(st, baseFreq, float(baseX + 20.0))\n"
                    . "        );";
                $source =~ s/\Q$layer\E/$layer_new/g;
            }
            my $octave_new = join("\n",
                'vec3 generate_octave(vec2 st, vec2 freq, float s, float blend, float layer) {',
                '    vec3 color = vec3(0.0);',
                '    if (NOISE_TYPE == 10) {',
                '        float baseX = float(float(st.x * freq.x) + s);',
                '        color.r = simplexValueWithUvX(st, freq, baseX, blend);',
                '        color.g = simplexValueWithUvX(st, freq, float(baseX + 10.0), blend);',
                '        color.b = simplexValueWithUvX(st, freq, float(baseX + 20.0), blend);',
                '        return color;',
                '    }',
                '    color.r = value(st, freq, s, blend);',
                '    color.g = value(st, freq, s + 10.0, blend);',
                '    color.b = value(st, freq, s + 20.0, blend);',
                '    return color;',
                '}',
            );
            $source =~ s/\Q$periodic_src\E/$periodic_dst/g;
            $source =~ s/\Q$octave\E/$octave_new/g;
            $source =~ s/\Qfloat base = map(75.0, 1.0, 100.0, 40.0, 1.0);\E/float base = 10.84848403930664;/g;
            $source =~ s/\Qfloat base = map(75.0, 1.0, 100.0, 6.0, 0.5);\E/float base = 1.8888888359069824;/g;
            $source =~ s/\Qfloat base = map(75.0, 1.0, 100.0, 20.0, 3.0);\E/float base = 7.292929649353027;/g;
        }
    }
    if (defined $canonical_key && $canonical_key eq 'synth3d/flythrough3d:precompute') {
        # FractalResult holds exactly three floats. The canonical kernel
        # lowers it to a vec3 (dist, trap, iterRatio as x, y, z), so the Perl
        # kernel follows the same lowering.
        my $struct = ($source =~ s{struct\s+FractalResult\s*\{.*?\n\};\n}{}s);
        die "flythrough3d canonical FractalResult pattern changed\n" unless $struct == 1;
        $source =~ s{\bFractalResult\b}{vec3}g;
        $source =~ s{\.dist\b}{.x}g;
        $source =~ s{\.trap\b}{.y}g;
        $source =~ s{\.iterRatio\b}{.z}g;
    }
    elsif (defined $canonical_key && $canonical_key eq 'synth3d/cell3d:precompute') {
        my $p = ($source =~ s{
            vec3\s+hash3\(vec3\s+p\)\s*\{\s*p\s*=\s*p\s*\+\s*float\(seed\)\s*\*\s*0\.1\s*;
        }{vec3 hash3(vec3 base, vec3 neighbor) \{
    float cpuSeedOffset = float(seed * 0.1);
    vec3 cpuCellPos = vec3(base + neighbor);
    vec3 p = vec3(base.x + float(neighbor.x + cpuSeedOffset), cpuCellPos.y + cpuSeedOffset, cpuCellPos.z + cpuSeedOffset);}gx);
        my $call = ($source =~ s{\Qvec3 randomOffset = hash3(cellPos);\E}{vec3 randomOffset = hash3(i, neighbor);}g);
        my $q = ($source =~ s{
            uvec3\s+q\s*=\s*uvec3\(\s*ivec3\(\s*p\s*\*\s*1000\.0\s*\)\s*\+\s*65536\s*\)\s*;
        }{uvec3 q = uvec3(ivec3(vec3(p * 1000.0)) + 65536);}gx);
        die "cell3d canonical hash3 pattern changed\n" unless $p == 1 && $call == 1 && $q == 1;
        # The canonical kernel adds the cell point with vec3.add, which rounds
        # each component to f32, and stores diff in a Float32Array; the Perl
        # codegen defers both roundings.
        my $point = ($source =~ s{
            vec3\s+cellPoint\s*=\s*(neighbor\s*\+\s*mix\(vec3\(0\.5\),\s*randomOffset,\s*jitter\))\s*;
        }{vec3 cellPoint = vec3($1);}gx);
        my $diff = ($source =~ s{vec3\s+diff\s*=\s*cellPoint\s*-\s*f\s*;}{vec3 diff = vec3(cellPoint - f);}g);
        die "cell3d canonical cell-point pattern changed\n" unless $point == 1 && $diff == 1;
    }
    elsif (defined $canonical_key && $canonical_key eq 'synth3d/noise3d:precompute') {
        my $ps = ($source =~ s{
            float\s+hash4\(vec4\s+p\)\s*\{\s*vec4\s+ps\s*=\s*p\s*\+\s*float\(seed\)\s*\*\s*0\.1\s*;
        }{float hash4(vec4 p, vec4 k) \{
    float cpuSeedOffset = float(seed * 0.1);
    vec4 cpuLatticeOffset = vec4(k + cpuSeedOffset);
    vec4 ps = vec4(p + cpuLatticeOffset);}gx);
        my $grad = ($source =~ s{
            vec4\s+grad4\(vec4\s+p\)\s*\{\s*
            float\s+h1\s*=\s*hash4\(p\);\s*float\s+h2\s*=\s*hash4\(p\s*\+\s*127\.1\);\s*
            float\s+h3\s*=\s*hash4\(p\s*\+\s*269\.5\);\s*float\s+h4\s*=\s*hash4\(p\s*\+\s*419\.2\);
        }{vec4 grad4(vec4 p, vec4 k) \{
    float h1 = hash4(p, k);
    float h2 = hash4(p, k + 127.1);
    float h3 = hash4(p, k + 269.5);
    float h4 = hash4(p, k + 419.2);}gx);
        my $corners = ($source =~ s{grad4\(vec4\(i\.xyz, (iw[01])\) \+ (vec4\([01],[01],[01],0\))\)}{grad4(vec4(i.xyz, $1), $2)}g);
        my $q = ($source =~ s{
            uvec4\s+q\s*=\s*uvec4\(\s*ivec4\(\s*ps\s*\*\s*1000\.0\s*\)\s*\+\s*65536\s*\)\s*;
        }{uvec4 q = uvec4(ivec4(vec4(ps * 1000.0)) + 65536);}gx);
        die "noise3d canonical hash4 pattern changed\n" unless $ps == 1 && $grad == 1 && $corners == 16 && $q == 1;
    }
    elsif (defined $canonical_key && $canonical_key eq 'synth/perlin:perlin') {
        my $p = ($source =~ s{
            float\s+hash3\(vec3\s+p\)\s*\{\s*//\s*Add\ seed\ to\ input\ to\ vary\ the\ noise\ pattern\s*
            p\s*=\s*p\s*\+\s*float\(seed\)\s*\*\s*0\.1\s*;
        }{float hash3(vec3 p, vec3 k) \{
    float cpuSeedOffset = float(seed * 0.1);
    vec2 cpuLatticeOffset = vec2(k.xy + cpuSeedOffset);
    p = vec3(p.x + cpuLatticeOffset.x, p.y + cpuLatticeOffset.y, float(p.z + cpuSeedOffset) + k.z);}gx);
        my $grad = ($source =~ s{
            vec3\s+grad3\(vec3\s+p\)\s*\{\s*//\s*Generate\ 3\ independent\ random\ values\s*
            float\s+h1\s*=\s*hash3\(p\);\s*float\s+h2\s*=\s*hash3\(p\s*\+\s*127\.1\);\s*
            float\s+h3\s*=\s*hash3\(p\s*\+\s*269\.5\);
        }{vec3 grad3(vec3 p, vec3 k) \{
    float h1 = hash3(p, k);
    float h2 = hash3(p, k + 127.1);
    float h3 = hash3(p, k + 269.5);}gx);
        my $corners = ($source =~ s{grad3\(vec3\(i\.xy, (iz[01])\) \+ (vec3\([01],[01],0\))\)}{grad3(vec3(i.xy, $1), $2)}g);
        my $q = ($source =~ s{
            uvec3\s+q\s*=\s*uvec3\(\s*ivec3\(\s*p\s*\*\s*1000\.0\s*\)\s*\+\s*65536\s*\)\s*;
        }{uvec3 q = uvec3(ivec3(vec3(p * 1000.0)) + 65536);}gx);
        die "perlin canonical hash3 pattern changed\n" unless $p == 1 && $grad == 1 && $corners == 8 && $q == 1;
    }
    elsif (defined $canonical_key && $canonical_key eq 'synth/navierStokes:nsSplat') {
        my $hash = ($source =~ s{\Qreturn fract(sin(x * 12.9898) * 43758.5453);\E}{return fract(float(float(sin(float(float(x) * 12.9898))) * 43758.5453));}g);
        if ($hash == 0 && $source =~ /\bnm_rand_f32\s*\(/ && $source =~ /\bnm_seed_u32\s*\(/) {
            # 2.x nsSplat uses shared integer hashing instead of hash11.
        } else {
            die "navierStokes canonical hash11 pattern changed\n" unless $hash == 1;
        }
    }
    elsif (defined $canonical_key && $canonical_key =~ m{^synth3d/(?:reactionDiffusion3d|cellularAutomata3d):simulate$}) {
        my $hash = ($source =~ s{
            float\s+hash3\(vec3\s+p\)\s*\{\s*
            p\s*=\s*p\s*\+\s*float\(seed\)\s*\*\s*0\.1;\s*
            p\s*=\s*fract\(p\s*\*\s*vec3\(0\.1031,\s*0\.1030,\s*0\.0973\)\);\s*
            p\s*\+=\s*dot\(p,\s*p\.yxz\s*\+\s*33\.33\);\s*
            return\s+fract\(\(p\.x\s*\+\s*p\.y\)\s*\*\s*p\.z\);\s*\}
        }{float hash3(vec3 p) {
    p = vec3(p + float(seed * 0.1));
    p = fract(p * vec3(0.1031, 0.1030, 0.0973));
    float cpuHashDot = dot(p, p.yxz + 33.33);
    return fract(float(float(float(p.x + p.y) + float(cpuHashDot + cpuHashDot)) * float(p.z + cpuHashDot)));
}}gx);
        die "3D simulation canonical hash3 pattern changed\n" unless $hash == 1;
    }
    return $source;
}

sub normalize {
    my ($source, $runtime_defines, $canonical_key, $includes, $roots) = @_;
    $runtime_defines = {} unless defined $runtime_defines;
    $source = expand_includes($source, $includes, $roots);
    $source = _canonical_compatibility($source, $canonical_key);
    my $body = _preprocess(_strip_comments($source), $runtime_defines);

    my (@out_lines, @outputs, @output_locations, @varyings);
    for my $line (split /\n/, $body, -1) {
        if ($line =~ /^\s*layout\s*\(([^)]*)\)\s*out\s+(\w+)\s+(\w+)\s*;\s*$/) {
            my ($layout, $type, $name) = ($1, $2, $3);
            my ($location) = $layout =~ /\blocation\s*=\s*(\d+)/;
            $location = scalar @output_locations unless defined $location;
            push @output_locations, { name => $name, location => 0 + $location, order => scalar @output_locations };
            push @out_lines, "$type $name;";
            next;
        }
        if ($line =~ /^\s*out\s+(\w+)\s+(\w+)\s*;\s*$/) {
            push @outputs, $2;
            push @output_locations, { name => $2, location => scalar @output_locations, order => scalar @output_locations };
            push @out_lines, "$1 $2;";
            next;
        }
        if ($line =~ /^\s*(?:flat\s+)?in\s+(\w+)\s+(\w+)\s*;\s*$/) {
            push @varyings, $2;
            next;    # codegen maps varyings to ctx uv
        }
        push @out_lines, $line;
    }

    # Declare runtime-define uniforms (they were lowered to runtime branches).
    my $decls = '';
    for my $name (sort keys %$runtime_defines) {
        my $t = $runtime_defines->{$name} eq 'float' ? 'float' : 'int';
        $decls .= "uniform $t $name;\n";
    }
    @outputs = map { $_->{name} }
        sort { $a->{location} <=> $b->{location} || $a->{order} <=> $b->{order} }
        @output_locations;
    return {
        source   => $decls . join("\n", @out_lines),
        outputs  => (@outputs ? \@outputs : ['fragColor']),
        varyings => \@varyings,
    };
}

sub _emitting {
    my ($stack) = @_;
    for (@$stack) { return 0 unless $_->{active} }
    return 1;
}

sub _preprocess {
    my ($source, $runtime_defines) = @_;
    my @out;
    my %defines;
    my @stack;      # frames: {kind => static|runtime|include_all, active, taken, outer}
    my $depth = 0;  # brace nesting of emitted content

    my $emit = sub {
        my ($line) = @_;
        push @out, $line;
        $depth += () = $line =~ /\{/g;
        $depth -= () = $line =~ /\}/g;
    };

    for my $raw (split /\n/, $source, -1) {
        my $s = $raw;
        $s =~ s/^\s+|\s+$//g;
        if ($s =~ /^#/) {
            (my $d = substr($s, 1)) =~ s/^\s+//;
            my ($head) = $d =~ /^(\S+)/;
            $head = '' unless defined $head;
            next if $head eq 'version' || $head eq 'extension' || $head eq 'pragma' || $head eq 'line';
            if ($head eq 'define') {
                if (_emitting(\@stack) && $d !~ /^define\s+\w+\(/) {    # object-like only
                    if ($d =~ /^define\s+(\w+)(?:\s+(.*))?$/) {
                        my $val = defined $2 ? $2 : '';
                        $val =~ s/^\s+|\s+$//g;
                        $defines{$1} = $val;
                    }
                }
                next;
            }
            if ($head eq 'undef') {
                if (_emitting(\@stack)) {
                    my (undef, $name) = split /\s+/, $d;
                    delete $defines{$name} if defined $name;
                }
                next;
            }
            if ($head eq 'ifdef' || $head eq 'ifndef' || $head eq 'if') {
                my $outer = _emitting(\@stack);
                if ($outer && _cond_runtime($d, $head, $runtime_defines)) {
                    if ($depth == 0) {
                        # Global-scope runtime #if gates whole declarations —
                        # include ALL branches; runtime dispatch happens at
                        # statement scope.
                        push @stack, { kind => 'include_all', active => 1, taken => 1, outer => $outer };
                    }
                    else {
                        $emit->('if (' . _glsl_cond($d, $head, \%defines) . ') {');
                        push @stack, { kind => 'runtime', active => 1, taken => 1, outer => $outer };
                    }
                }
                else {
                    my $val = $outer ? _eval_cond($d, $head, \%defines, $runtime_defines) : 0;
                    push @stack, { kind => 'static', active => ($outer && $val), taken => $val, outer => $outer };
                }
                next;
            }
            if ($head eq 'elif') {
                my $fr = $stack[-1];
                if ($fr->{kind} eq 'include_all') { }
                elsif ($fr->{kind} eq 'runtime') {
                    $emit->('} else if (' . _glsl_cond($d, 'if', \%defines) . ') {');
                    $fr->{active} = 1;
                }
                else {
                    if ($fr->{taken}) { $fr->{active} = 0 }
                    else {
                        my $val = $fr->{outer} ? _eval_cond($d, 'if', \%defines, $runtime_defines) : 0;
                        $fr->{active} = ($fr->{outer} && $val);
                        $fr->{taken} ||= $val;
                    }
                }
                next;
            }
            if ($head eq 'else') {
                my $fr = $stack[-1];
                if ($fr->{kind} eq 'include_all') { }
                elsif ($fr->{kind} eq 'runtime') {
                    $emit->('} else {');
                    $fr->{active} = 1;
                }
                else {
                    $fr->{active} = ($fr->{outer} && !$fr->{taken}) ? 1 : 0;
                    $fr->{taken}  = 1;
                }
                next;
            }
            if ($head eq 'endif') {
                my $fr = pop @stack;
                $emit->('}') if $fr && $fr->{kind} eq 'runtime';
                next;
            }
            next;    # unknown directive
        }
        $emit->(_expand($raw, \%defines)) if _emitting(\@stack);
    }
    return join "\n", @out;
}

sub _expand {
    my ($line, $defines) = @_;
    return $line unless %$defines;
    for (1 .. 16) {
        my $changed = 0;
        $line =~ s/\b([A-Za-z_]\w*)\b/
            exists $defines->{$1} ? do { $changed = 1; $defines->{$1} } : $1
        /ge;
        last unless $changed;
    }
    return $line;
}

sub _cond_runtime {
    my ($directive, $head, $runtime_defines) = @_;
    # #ifdef/#ifndef are about DEFINEDNESS: a runtime define is always
    # "defined" (bound as a uniform). Only `#if <expr>` needs lowering.
    return 0 if !%$runtime_defines || $head eq 'ifdef' || $head eq 'ifndef';
    my %idents = map { $_ => 1 } $directive =~ /\b([A-Za-z_]\w*)\b/g;
    for my $rd (keys %$runtime_defines) {
        return 1 if $idents{$rd};
    }
    return 0;
}

sub _strip_kw {
    my ($directive) = @_;
    $directive =~ s/^(?:elif|ifdef|ifndef|if)\b\s*//;
    $directive =~ s/^\s+|\s+$//g;
    return $directive;
}

sub _glsl_cond {
    my ($directive, $head, $defines) = @_;
    return 'true'  if $head eq 'ifdef';
    return 'false' if $head eq 'ifndef';
    return _expand(_strip_kw($directive), $defines);
}

sub _eval_cond {
    my ($directive, $head, $defines, $runtime_defines) = @_;
    if ($head eq 'ifdef' || $head eq 'ifndef') {
        my (undef, $n) = split /\s+/, $directive;
        my $defined = (defined $n && (exists $defines->{$n} || exists $runtime_defines->{$n})) ? 1 : 0;
        return $head eq 'ifdef' ? $defined : (1 - $defined);
    }
    my $expr = _strip_kw($directive);
    $expr =~ s/defined\s*\(\s*(\w+)\s*\)/exists $defines->{$1} ? 1 : 0/ge;
    $expr =~ s/defined\s+(\w+)/exists $defines->{$1} ? 1 : 0/ge;
    $expr = _expand($expr, $defines);
    # Hex literals evaluate numerically (translate before the letter scrub
    # below would zero the 'x').
    $expr =~ s/\b0[xX][0-9a-fA-F]+\b/hex($&)/ge;
    # undefined identifiers evaluate to 0 in C/GLSL #if; keep true/false
    $expr =~ s/\b([A-Za-z_]\w*)\b/($1 eq 'true' || $1 eq 'false') ? $1 : '0'/ge;
    $expr =~ s/\btrue\b/1/g;
    $expr =~ s/\bfalse\b/0/g;
    # Only arithmetic/comparison/logic characters may remain; then eval. The
    # charset admits < and > individually, but adjacent <> would be Perl's
    # readline operator (blocks on STDIN) — reject it outright.
    return 0 if $expr =~ /[^\d\s()<>=!&|^+\-*\/%~]/;
    return 0 if $expr =~ /<\s*>/;
    my $result = eval $expr;    ## no critic (eval of sanitized numeric expr)
    return $@ ? 0 : ($result ? 1 : 0);
}

1;
