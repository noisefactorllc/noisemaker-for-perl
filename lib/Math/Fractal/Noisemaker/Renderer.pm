package Math::Fractal::Noisemaker::Renderer;

# Render a bundled effect: load metadata + transpiled kernel, run the pass(es).
#
# Faithful port of the (167/167 parity-proven) Python renderer: canonical
# uniforms matching createCanonicalBindings, seed threading into an effect's
# own `seed` param, texture-filter model (only the declared externalTexture is
# 'linear'; pooled surfaces stay 'nearest'), per-pass quantization to the
# attachment's texture format, multi-pass named-attachment tracking, and
# pass-level uniform aliases.

use strict;
use warnings;
use File::Basename ();
use File::Spec     ();
use JSON::PP       ();
use Exporter 'import';
use POSIX          ();
use Scalar::Util qw(looks_like_number blessed);
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);

use Math::Fractal::Noisemaker::CpuFrameExportAdapter;
use Math::Fractal::Noisemaker::Automation qw(
    is_automation_value
    is_bound_value
    is_bound_vector
    resolve_automation_uniform
);
use Math::Fractal::Noisemaker::ViewContext qw(
    default_view_bindings
    evaluate_program_view_globals
    normalize_view_bindings
);
use Math::Fractal::Noisemaker::DSL qw(compile_dsl);
use Math::Fractal::Noisemaker::ExternalInput qw(external_data_surface empty_mesh_data);
use Math::Fractal::Noisemaker::FrameExportQueue;
use Math::Fractal::Noisemaker::KernelCache;
use Math::Fractal::Noisemaker::Legacy1x ();
use Math::Fractal::Noisemaker::MeshRender;
use Math::Fractal::Noisemaker::Iteration qw(
    compute_iteration_groups
    group_owner_state_size
    is_particle_state_name
    iteration_delta_time
    iteration_time
    shared_global_texture
    wrap01
);

my %RADIAN_ROTATION_RENDERERS = map { $_ => 1 } qw(
    render/renderLandscape3d
    render/pointsRender
    render/pointsBillboardRender
);
my $DEG_TO_RAD = 3.141592653589793 / 180.0;

sub _with_rotation_radians {
    my ($effect_id, $uniforms) = @_;
    return $uniforms unless defined $effect_id && $RADIAN_ROTATION_RENDERERS{$effect_id};
    my $degrees = $uniforms->{rotation};
    return $uniforms unless defined $degrees;
    if (!ref $degrees && looks_like_number($degrees)) {
        $uniforms->{rotation} = f32(($degrees + 0.0) * $DEG_TO_RAD);
    }
    elsif (ref $degrees eq 'ARRAY') {
        $uniforms->{rotation} = [ map { f32(($_ + 0.0) * $DEG_TO_RAD) } @$degrees ];
    }
    return $uniforms;
}
use Math::Fractal::Noisemaker::PassRunner qw(run_pass run_pass_deriv run_pass_mrt);
use Math::Fractal::Noisemaker::Runtime;
use Math::Fractal::Noisemaker::Surface;
use Math::Fractal::Noisemaker::SinkManager;
use Math::Fractal::Noisemaker::TextureFormat qw(quantize_texture);
use Math::Fractal::Noisemaker::Adapters      ();
use Math::Fractal::Noisemaker::DrawOps       ();
use Math::Fractal::Noisemaker::OverlayGen    ();
use Math::Fractal::Noisemaker::PaletteData   ();

our @EXPORT_OK = qw(render_effect render_dsl meta bundle_dir);

my $_JSON = JSON::PP->new->utf8;
my $META;
my $CACHE = Math::Fractal::Noisemaker::KernelCache->new;

sub f32 { unpack('f', pack('f', $_[0])) }

sub _is_chain_bundle {
    my ($value) = @_;
    return ref $value eq 'HASH' && exists $value->{image};
}

sub _chain_bundle {
    my ($value) = @_;
    return $value if _is_chain_bundle($value);
    return { image => $value, volume => undef, geometry => undef, volumeSize => undef };
}

sub _bundle_output {
    my ($name, $input, $resources) = @_;
    return $input unless defined $name;
    return $input if $name eq 'inputTex' || $name eq 'inputTex3d' || $name eq 'inputGeo';
    return $resources->{$name};
}

sub bundle_dir {
    return $ENV{NOISEMAKER_BUNDLE}
        || File::Spec->catdir(File::Basename::dirname(__FILE__), 'bundle');
}

sub meta {
    my $edition = Math::Fractal::Noisemaker::Legacy1x::current_edition();
    return $edition->{meta} if defined $edition;
    if (!$META) {
        my $path = File::Spec->catfile(bundle_dir(), 'metadata.json');
        open my $fh, '<:raw', $path or die "cannot read bundle metadata $path: $!\n";
        local $/;
        $META = $_JSON->decode(scalar <$fh>);
    }
    return $META;
}

sub _kernel_for {
    my ($key) = @_;
    if (my $edition = Math::Fractal::Noisemaker::Legacy1x::current_edition()) {
        my $kernels = $edition->{kernels};
        return $kernels->{$key} if ref $kernels eq 'HASH' && exists $kernels->{$key};
        my $kernel_files = $edition->{kernel_files};
        if (ref $kernel_files ne 'HASH' || !exists $kernel_files->{$key}) {
            die "legacy 1.x edition $edition->{resolved_version} has no bundled kernel for $key\n";
        }
        my $path = $kernel_files->{$key};
        return $edition->{kernel_cache}->get(
            $key,
            sub {
                open my $fh, '<:raw', $path or die "cannot read legacy 1.x kernel $path: $!\n";
                local $/;
                return scalar <$fh>;
            }
        );
    }
    return $CACHE->get(
        $key,
        sub {
            (my $fname = $key) =~ s{[/:]}{__}g;
            my $path = File::Spec->catfile(bundle_dir(), 'kernels', 'perl', "$fname.pl");
            open my $fh, '<:raw', $path or die "cannot read kernel $path: $!\n";
            local $/;
            return scalar <$fh>;
        }
    );
}

sub _parse_hex {
    my ($s) = @_;
    $s =~ s/^#//;
    $s = join '', map { $_ x 2 } split //, $s if length($s) == 3;
    my @rgb = map { hex(substr($s, $_ * 2, 2)) / 255.0 } 0 .. 2;
    if (length($s) >= 8) {
        push @rgb, hex(substr($s, 6, 2)) / 255.0;
    }
    return \@rgb;
}

sub _choice_value {
    my ($spec, $value) = @_;
    return undef if !defined $value || ref $value || ref $spec->{choices} ne 'HASH';
    my ($key) = $value =~ /([^.]+)$/;
    my $choices = $spec->{choices};
    my $choice = exists $choices->{$value} ? $choices->{$value}
        : defined $key ? $choices->{$key} : undef;
    # Catalog dropdowns also contain non-selectable group headings (null).
    return _finite_number($choice) ? $choice : undef;
}

sub _coerce {
    my ($spec, $value) = @_;
    my $t = $spec->{type} || '';
    $value = $spec->{default} unless defined $value;
    # An `osc(...)` automation value (numeric params only, matching the JS
    # EffectDefinition.normalizeValue contract) is kept as-is here and resolved
    # to a concrete number per render in _run_state_once; other types keep
    # rejecting it (their validation path runs first and dies).
    if (($t eq 'float' || $t eq 'int') && is_automation_value($value)) {
        return $value;
    }
    if ($t =~ /\A(?:float|int|enum|member|palette)\z/
        && defined $value && !looks_like_number($value)) {
        my $choice = _choice_value($spec, $value);
        $value = $choice if defined $choice;
    }
    if ($t eq 'color') {
        $value = _parse_hex($value) if defined $value && !ref $value;
        my @components = @{ $value || [0, 0, 0] };
        # A color uniform is vec3; the effect's separate alpha parameter owns opacity.
        return [map { f32($_) } @components[0 .. 2]];
    }
    if ($t eq 'vec2' || $t eq 'vec3' || $t eq 'vec4' || $t eq 'mat3') {
        if ($t eq 'vec3' && is_bound_vector($value)) {
            return [map { is_automation_value($_) ? $_ : f32($_) } @$value];
        }
        if (defined $value && !ref $value) {    # CLI --param: "0.1,0.2,0.3"
            $value = [map { 0 + $_ } split /,/, $value];
        }
        return [map { f32($_) } @{ $value || [] }];
    }
    if ($t eq 'float') {
        return f32(defined $value ? $value : 0);
    }
    if ($t eq 'int' || $t eq 'enum' || $t eq 'member' || $t eq 'palette') {
        if (defined $value && !looks_like_number($value)) {    # enum name lookup
            return 0;    # CDN member with no inline choices: 0th member
        }
        if ($t eq 'int') {
            my $has_bounds = defined $spec->{min} || defined $spec->{max};
            return coerce_discrete_int(
                defined $value ? $value : 0,
                clamp => $has_bounds ? 1 : 0,
                min   => $spec->{min},
                max   => $spec->{max},
            );
        }
        return int(defined $value ? $value : 0);
    }
    if ($t eq 'bool' || $t eq 'boolean') {
        if (defined $value && $value =~ /^\s*(?:1|true|yes|on)\s*$/i) { return 1 }
        if (defined $value && $value =~ /^\s*(?:0|false|no|off)\s*$/i) { return 0 }
        return (defined $value && $value) ? 1 : 0;
    }
    return $value;
}

use constant DISCRETE_INT_LIMIT => 16777216;    # 2^24

sub _finite_number {
    my ($value) = @_;
    return defined $value && !ref $value && looks_like_number($value)
        && POSIX::isfinite(0 + $value);
}

# Exact binary64 ECMAScript Math.round semantics: half rounds toward +Infinity
# without x + 0.5 overflow at 0.49999999999999994; discrete zero canonicalizes to 0.
sub js_round {
    my ($value) = @_;
    die "expected a finite number\n" unless _finite_number($value);
    my $n = 0 + $value;
    my $whole = POSIX::floor($n);
    my $rounded = ($n - $whole) >= 0.5 ? ($whole + 1) : $whole;
    return $rounded == 0 ? 0 : $rounded;
}

# Round via js_round, refuse non-finite or |round(x)| >= 2^24, and optionally
# clamp to [min, max] after rounding.
sub coerce_discrete_int {
    my ($value, %opt) = @_;
    die "expected a finite integer\n"
        if !defined $value || ref $value || JSON::PP::is_bool($value) || !_finite_number($value);
    if (!ref($value) && $value =~ /\A\s*(?:0[xXbBoO]|NaN|Inf)/i) {
        die "expected a finite base-10 integer\n";
    }
    my $rounded = js_round($value);
    if (abs($rounded) >= DISCRETE_INT_LIMIT) {
        die "integer magnitude must be below 2^24 (" . DISCRETE_INT_LIMIT . ")\n";
    }
    if ($opt{clamp}) {
        if (defined $opt{min}) {
            die "non-finite min bound\n" unless _finite_number($opt{min});
            my $lo = js_round($opt{min});
            $rounded = $lo if $rounded < $lo;
        }
        if (defined $opt{max}) {
            die "non-finite max bound\n" unless _finite_number($opt{max});
            my $hi = js_round($opt{max});
            $rounded = $hi if $rounded > $hi;
        }
    }
    return $rounded == 0 ? 0 : $rounded;
}

# The consumer-range spec upstream's expander builds for automation scaling
# (shaders/src/runtime/expander.js uniformSpecs): a float/int parameter without
# choices scales the 0..1 automation output into its declared min..max (0..100
# when undeclared); an int parameter with choices (a conditional selector) is
# only rounded to the selected integer, scaled into its declared range when it
# declares one. Everything else gets no spec, so an automation value resolves
# unscaled.
sub _automation_param_spec {
    my ($param) = @_;
    return undef unless ref $param eq 'HASH';
    my $type = $param->{type} || '';
    if (($type eq 'float' || $type eq 'int') && !$param->{choices}) {
        return {
            min => defined $param->{min} ? $param->{min} : 0,
            max => defined $param->{max} ? $param->{max} : 100,
        };
    }
    if ($type eq 'int' && $param->{choices}) {
        my $spec = { type => 'int' };
        if (_finite_number($param->{min}) && _finite_number($param->{max})) {
            $spec->{min} = $param->{min};
            $spec->{max} = $param->{max};
        }
        return $spec;
    }
    return undef;
}

# Resolves `osc(...)` automation values in a step's params to concrete numbers
# for this render, using $time (the normalized 0..1 loop time the canonical
# kernels receive). Returns undef when no param carries automation, leaving the
# caller's params object unchanged, so every pre-existing program keeps its
# exact identity and byte-identical render path. Only float/int params resolve
# (the JS engine accepts automation on those types alone); other types keep the
# raw value so validation rejects the program. Resolved floats snap to f32 here
# because the JS engine packs the resolved double into a Float32Array uniform.
sub _resolve_effect_automation {
    my ($eff, $params, $time) = @_;
    my $has_automation = 0;
    for my $value (values %$params) {
        if (is_bound_value($value)) { $has_automation = 1; last }
    }
    return undef unless $has_automation;
    my $specs = ($eff || {})->{params} || {};
    my %resolved;
    for my $name (sort keys %$params) {
        my $value = $params->{$name};
        my $spec  = $specs->{$name};
        my $type  = ref $spec eq 'HASH' ? ($spec->{type} || '') : '';
        if (is_automation_value($value) && ($type eq 'float' || $type eq 'int')) {
            my $resolved = resolve_automation_uniform($value, $time, _automation_param_spec($spec));
            $resolved{$name} = $type eq 'float' && !ref $resolved ? f32($resolved) : $resolved;
        }
        elsif (is_bound_vector($value) && ($type eq 'vec2' || $type eq 'vec3' || $type eq 'vec4')) {
            my $resolved = resolve_automation_uniform($value, $time, _automation_param_spec($spec));
            $resolved{$name} = ref $resolved eq 'ARRAY' ? [ map { f32($_) } @$resolved ] : $resolved;
        }
        else {
            $resolved{$name} = $value;
        }
    }
    return \%resolved;
}

# The volumeSize inheritance cpu's renderer applies around every effectParams
# resolution (runtime/renderer.js inheritVolumeSize): a volume-* effect with a
# volumeSize param adopts the chain input volume's width. Mutates $params in
# place; callers own a fresh hash on the automation refresh path.
sub _inherit_volume_size {
    my ($effect_id, $eff, $params, $input_bundle) = @_;
    my $volume = ($input_bundle || {})->{volume};
    my $domain = $eff->{domain} || 'image';
    return unless defined $volume && exists(($eff->{params} || {})->{volumeSize});
    return unless $domain =~ /\Avolume-(?:generator|filter|renderer)\z/;
    my $volume_size     = $volume->width;
    my $expected_height = $volume_size * $volume_size;
    die "$effect_id input volume atlas expected ${volume_size}x${expected_height}, received "
        . $volume->width . 'x' . $volume->height . "\n"
        if $volume->height != $expected_height;
    $params->{volumeSize} = $volume_size;
    return;
}

# Slider ranges and numeric dropdown choices are UI hints: callers also use
# small CPU state buffers and seeds outside those ranges. Reject malformed
# values without clamping or changing valid numeric rendering behavior.
# The reference rejects a numeric parameter outside its declared min/max
# (src/effects/definition.js: `Parameter "<name>" must be at most <max>`).
sub _check_range {
    my ($spec, $value, $bad) = @_;
    my ($min, $max) = @$spec{qw(min max)};
    my $range = join ' to ', map { defined $_ ? 0 + $_ : $_ } grep { defined } $min, $max;
    $bad->("must be at least " . (0 + $min) . " (declared range $range)")
        if _finite_number($min) && $value < $min;
    $bad->("must be at most " . (0 + $max) . " (declared range $range)")
        if _finite_number($max) && $value > $max;
}

sub _validate_parameters {
    my ($effect_id, $effect, $params) = @_;
    die "Parameters for $effect_id must be a hash reference\n" unless ref $params eq 'HASH';
    my $specs = $effect->{params} || {};
    for my $name (sort keys %$params) {
        die "Unknown parameter '$name' for $effect_id; accepted: "
            . join(', ', @{ $effect->{paramOrder} || [sort keys %$specs] }) . "\n"
            unless exists $specs->{$name};
        my $value = $params->{$name};
        next unless defined $value;    # undef requests the catalog default
        my $spec = $specs->{$name};
        my $type = $spec->{type} || '';
        my $bad = sub { die "Invalid parameter '$name' for $effect_id: $_[0]\n" };
        # An `osc(...)` automation value (numeric params only, matching the JS
        # EffectDefinition.normalizeValue contract) is kept as-is here and
        # resolved to a concrete number per render in _run_state_once; other
        # types keep rejecting it.
        if (is_automation_value($value)) {
            $bad->('does not accept an osc() automation value') unless $type eq 'float' || $type eq 'int';
            next;
        }
        if ($type =~ /\A(?:float|int|enum|member|palette)\z/ && !_finite_number($value)) {
            my $choice = _choice_value($spec, $value);
            $value = $choice if defined $choice;
        }
        if ($type eq 'float') {
            $bad->('expected a finite number') unless _finite_number($value);
            _check_range($spec, $value, $bad);
        }
        elsif ($type =~ /\A(?:int|enum|member|palette)\z/) {
            if (_finite_number($value)) {
                if ($type eq 'int') {
                    my $rounded = eval { coerce_discrete_int($value) };
                    $bad->($@ =~ s/\n\z//r) if $@;
                    _check_range($spec, $rounded, $bad);
                }
                else {
                    $bad->('expected an integer') unless $value == int($value);
                    _check_range($spec, $value, $bad);
                }
            }
            else {
                my $choices = ref $spec->{choices} eq 'HASH' ? $spec->{choices} : {};
                # Some shared enums have only their default in the bundle.
                next if !keys %$choices && !ref $value && defined $spec->{default} && !ref $spec->{default}
                    && $value eq $spec->{default};
                my @names = sort grep { _finite_number($choices->{$_}) } keys %$choices;
                $bad->('expected an integer or a named choice'
                    . (@names ? '; choices: ' . join(', ', @names) : ''));
            }
        }
        elsif ($type eq 'bool' || $type eq 'boolean') {
            next if JSON::PP::is_bool($value);
            $bad->('expected a boolean (0, 1, true, false, yes, no, on, off)')
                unless !ref $value && $value =~ /\A\s*(?:0|1|true|false|yes|no|on|off)\s*\z/i;
        }
        elsif ($type eq 'color') {
            if (!ref $value) {
                $bad->('expected #RGB, #RRGGBB, #RRGGBBAA, or an RGB/RGBA array')
                    unless $value =~ /\A\#?(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})\z/;
            }
            else {
                $bad->('expected three or four finite color components')
                    unless ref $value eq 'ARRAY' && (@$value == 3 || @$value == 4)
                        && !grep { !_finite_number($_) } @$value;
            }
        }
        elsif ($type =~ /\Avec([234])\z/ || $type eq 'mat3') {
            my $length = $type eq 'mat3' ? 9 : substr($type, -1);
            my $items = ref $value ? $value : [split /,/, $value, -1];
            $bad->("expected $length finite components")
                unless ref $items eq 'ARRAY' && @$items == $length
                    && !grep { !(_finite_number($_) || ($type eq 'vec3' && is_automation_value($_))) } @$items;
        }
        elsif ($type eq 'string') {
            $bad->('expected a string') if ref $value;
        }
        elsif ($type eq 'surface') {
            $bad->('bind surfaces in the inputs hash, not the parameters hash');
        }
        elsif ($type eq 'volume' || $type eq 'geometry') {
            # These catalog markers describe the chain input. They do not
            # select arbitrary resources; actual surfaces use the inputs hash.
            next if !ref $value && defined $spec->{default} && $value eq $spec->{default};
            my $binding = $type eq 'volume' ? 'inputTex3d' : 'inputGeo';
            $bad->("bind $type resources using $binding in the inputs hash");
        }
    }
}

# Pack synth/remap's std140 data[267] block from the bound uniforms — port of
# the reference remapUniformData. At zoneCount=0 this yields the background
# color for every pixel.
sub _remap_uniform_data {
    my ($u, $width, $height) = @_;
    my $g = sub { my ($name, $default) = @_; defined $u->{$name} ? $u->{$name} : $default };
    my @data = map { [0.0, 0.0, 0.0, 0.0] } 1 .. 267;
    my $bg = $g->('bgColor', [0, 0, 0]);
    # Elements snap to f32 — the reference packs a Float32Array (numpy F32).
    $data[0] = [map { f32($_) } $bg->[0], $bg->[1], $bg->[2], $g->('bgAlpha', 1)];
    $data[1] = [map { f32($_) } $g->('zoneCount', 0), $g->('smoothEdge', 0.04), 0, $g->('time', 0)];
    for my $zone (0 .. 7) {
        $data[ 2 + $zone ] = [
            map { f32($_) } $g->("zone${zone}_count", 0), $g->("zone${zone}_active", 0),
            0, $g->("zone${zone}_alpha", 1),
        ];
        for my $pair (0 .. 31) {
            my $v = $g->("zone${zone}_v${pair}", [0, 0, 0, 0]);
            $data[ 10 + $zone * 32 + $pair ] = [map { f32($_) } @$v];
        }
    }
    $data[266] = [0.0 + $width, 0.0 + $height, 0, 0];
    return \@data;
}

# Match the reference engine's createCanonicalBindings.
sub _canonical_uniforms {
    my ($width, $height, $time, $seed, $effect_uniforms, $frame, $delta_time, $full_width, $full_height, $view_globals) = @_;
    $frame = 0 unless defined $frame;
    $delta_time = 0 unless defined $delta_time;
    $full_width = $width unless defined $full_width;
    $full_height = $height unless defined $full_height;
    my $res    = [0.0 + $width, 0.0 + $height];
    my $full   = [0.0 + $full_width, 0.0 + $full_height];
    # Upstream's Pipeline computes the aspect reciprocals CPU-side and uploads
    # them as uniforms instead of dividing in-shader; the transpiled kernels
    # read them as plain bindings, so build them the same way: tiling uses the
    # full image's aspect and dimensions, otherwise the render's own.
    my $aspect_value = $full_width / $full_height;
    my $aspect = f32($aspect_value);
    my $resolved_view = defined $view_globals
        ? normalize_view_bindings($view_globals)
        : default_view_bindings($width, $height, undef, undef);
    my %u = (
        renderScale => f32(1.0),
        speed       => 0,
        seed        => f32($seed),
        centerLoX   => 0,
        centerLoY   => 0,
        size        => [0.0, 0.0, 0.0, 0.0],
        motion      => [0.0, 0.0, 0.0, 0.0],
    );
    %u = (%u, %$effect_uniforms);    # effect params override base defaults
    %u = (
        %u,
        resolution     => $res,      # canonical values always win
        fullResolution => $full,
        tileOffset     => [0.0, 0.0],
        aspectRatio    => $aspect,
        aspect         => $aspect,
        aspectInv      => f32(1.0 / $aspect_value),
        invFullResolution => [f32(1.0 / $full_width), f32(1.0 / $full_height)],
        time           => f32($time),
        globalTime     => f32($time),
        deltaTime      => f32($delta_time),
        frame          => int($frame),
        %$resolved_view,
    );
    return \%u;
}

sub _normalized_params {
    my ($eff, $params, $seed) = @_;
    my %normalized;
    for my $name (sort keys %{ $eff->{params} || {} }) {
        my $spec = $eff->{params}{$name};
        next unless ref $spec eq 'HASH';
        next if ($spec->{type} || '') eq 'surface';
        my $value = ($name eq 'seed' && !exists $params->{seed}) ? $seed : $params->{$name};
        $normalized{$name} = _coerce($spec, $value);
    }
    return \%normalized;
}

sub _effect_bindings {
    my ($eff, $normalized, $inputs, $blank) = @_;
    my (%uniforms, %surfaces);
    for my $name (sort keys %{ $eff->{params} || {} }) {
        my $spec = $eff->{params}{$name};
        next unless ref $spec eq 'HASH';
        if (($spec->{type} || '') eq 'surface') {
            my $sampler = $spec->{uniform} || $spec->{texture} || $name;
            my $provided = defined $inputs->{$sampler} ? $inputs->{$sampler} : $inputs->{$name};
            $surfaces{$sampler} = defined $provided ? $provided : $blank;
            $uniforms{ $spec->{colorModeUniform} } = defined $provided ? 1 : 0
                if defined $spec->{colorModeUniform};
            next;
        }
        my $value = $normalized->{$name};
        $uniforms{ $spec->{uniform} } = $value if defined $spec->{uniform};
        $uniforms{ $spec->{define} }  = $value if defined $spec->{define};
    }

    if (($eff->{namespace} || '') eq 'classicNoisedeck') {
        my ($palette_name) = grep {
            ref $eff->{params}{$_} eq 'HASH' && ($eff->{params}{$_}{type} || '') eq 'palette'
        } sort keys %{ $eff->{params} || {} };
        if (defined $palette_name) {
            my $index = $normalized->{$palette_name};
            my $table = \@Math::Fractal::Noisemaker::PaletteData::PALETTE_DATA;
            if (defined $index && $index =~ /^\d+$/ && $index > 0 && $index <= @$table) {
                my $entry = $table->[ $index - 1 ];
                $uniforms{paletteAmp}    = [@{$entry}[0 .. 2]];
                $uniforms{paletteFreq}   = [@{$entry}[4 .. 6]];
                $uniforms{paletteOffset} = [@{$entry}[8 .. 10]];
                $uniforms{palettePhase}  = [@{$entry}[12 .. 14]];
                $uniforms{paletteMode}   = $entry->[3] == 0 ? 3 : int($entry->[3]);
            }
        }
    }
    return (\%uniforms, \%surfaces);
}

sub _texture_dimension {
    my ($spec, $axis, $params, $width, $height, $resources) = @_;
    my $fallback = $axis eq 'width' ? $width : $height;
    return $fallback if !defined $spec || (!ref $spec && $spec =~ /\A(?:input|screen|auto|resolution|100%)\z/);
    if (!ref $spec && $spec =~ /\A\d+(?:\.\d+)?%\z/) {
        (my $percent = $spec) =~ s/%\z//;
        my $value = int($fallback * $percent / 100 + 0.5);
        return $value > 0 ? $value : 1;
    }
    if (!ref $spec) {
        my $value = int($spec + 0.5);
        return $value > 0 ? $value : 1;
    }
    if (ref $spec eq 'HASH' && exists $spec->{inputOverride}) {
        my $input = ($resources || {})->{ $spec->{inputOverride} };
        return $axis eq 'width' ? $input->width : $input->height if defined $input;
    }
    if (ref $spec eq 'HASH' && exists $spec->{param}) {
        my $has_transform
            = defined $spec->{power} || defined $spec->{multiply} ? 1 : 0;
        my $param_default
            = defined $spec->{paramDefault} ? $spec->{paramDefault}
            : defined $spec->{default}      ? $spec->{default}
            : 64;
        my $value
            = defined $params->{ $spec->{param} } ? $params->{ $spec->{param} } : $param_default;
        $value *= $spec->{multiply} if defined $spec->{multiply};
        $value = $value ** $spec->{power} if defined $spec->{power};
        # Canonical behavior: a transformed dimension falls back to the plain
        # authored default when the parameter is absent, bypassing transforms.
        $value = $spec->{default}
            if $has_transform && !defined $params->{ $spec->{param} } && defined $spec->{default};
        $value = 64 unless defined $value;
        $value = int($value + 0.5);
        return $value > 0 ? $value : 1;
    }
    if (ref $spec eq 'HASH' && exists $spec->{screenDivide}) {
        my $divisor = defined $params->{ $spec->{screenDivide} }
            ? $params->{ $spec->{screenDivide} }
            : defined $spec->{default} ? $spec->{default} : 1;
        $divisor = 1 unless defined $divisor && $divisor > 0;
        my $value = int(($fallback + $divisor - 1) / $divisor);
        return $value > 0 ? $value : 1;
    }
    if (ref $spec eq 'HASH' && exists $spec->{scale}) {
        my $value = int($fallback * $spec->{scale});
        my $clamp = $spec->{clamp};
        if (ref $clamp eq 'HASH') {
            $value = $clamp->{min} if defined $clamp->{min} && $value < $clamp->{min};
            $value = $clamp->{max} if defined $clamp->{max} && $value > $clamp->{max};
        }
        return $value > 0 ? $value : 1;
    }
    die "Unsupported canonical texture dimension\n";
}

sub _destination {
    my ($eff, $name, $params, $width, $height, $pass, $resources) = @_;
    my $spec = ($eff->{textures} || {})->{$name} || {};
    my $viewport = ($pass || {})->{viewport} || {};
    my $dest_width  = _texture_dimension(
        $viewport->{w} // $viewport->{width} // $spec->{width},
        'width', $params, $width, $height, $resources,
    );
    my $dest_height = _texture_dimension(
        $viewport->{h} // $viewport->{height} // $spec->{height},
        'height', $params, $width, $height, $resources,
    );
    return Math::Fractal::Noisemaker::Surface->new($dest_width, $dest_height);
}

sub _format_for {
    my ($eff, $name) = @_;
    return (($eff->{textures} || {})->{$name} || {})->{format} || 'rgba16f';
}

# The value every particle behavior's inherit-sized texture memory falls back to
# when no group owner supplies a stateSize (cpu's PARTICLE_STATE_FALLBACK_SIZE).
my $PARTICLE_STATE_FALLBACK_SIZE = 256;

# The particle emitter owns global_xyz and its own stateSize. Downstream
# particle effects always inherit `stateSize` from the group owner (2.x omits
# redundant `inherit: true`, while legacy 1.x definitions may set it).
sub _declares_inherited_state_size_textures {
    my ($eff) = @_;
    my $textures = $eff->{textures} || {};
    return 0 if exists $textures->{global_xyz};
    for my $texture (values %$textures) {
        next unless ref $texture eq 'HASH';
        for my $spec (@{ $texture}{ qw(width height) }) {
            return 1 if ref $spec eq 'HASH'
                && defined $spec->{param} && $spec->{param} eq 'stateSize';
        }
    }
    return 0;
}

sub _prepare_state {
    my ($step, $width, $height, $seed, $owner_state_size, $input_bundle, $time) = @_;
    my $eff = meta()->{effects}{ $step->{effect_id} }
        or die "unknown effect '$step->{effect_id}' (not in bundle)\n";
    _validate_parameters($step->{effect_id}, $eff, $step->{params});
    my %raw = %{ $step->{params} };
    # cpu's initializeGroupStepState: a joining step inherits the group owner's
    # stateSize whenever it declares a stateSize param — or when its own
    # textures read the scope's stateSize through an `inherit: true` dimension
    # (a joining behavior's base-color memory). With no owner, a behavior that
    # declares only inherit-sized textures still sizes them from the shared
    # particle fallback, while a standalone effect with its own stateSize keeps
    # its default.
    my $declares_state_size = exists(($eff->{params} || {})->{stateSize}) ? 1 : 0;
    my $inherit_textures    = _declares_inherited_state_size_textures($eff);
    my $inherited_state_size;
    if (defined $owner_state_size && ($declares_state_size || $inherit_textures)) {
        $inherited_state_size = $owner_state_size;
    }
    elsif (!$declares_state_size && $inherit_textures) {
        $inherited_state_size = $PARTICLE_STATE_FALLBACK_SIZE;
    }
    $raw{stateSize} = $inherited_state_size if defined $inherited_state_size;
    my $raw_params = _normalized_params($eff, \%raw, $seed);
    # cpu's initializeGroupStepState resolves automation params once at the
    # render's normalized time: this init-time view feeds iterationCount,
    # stateSize, and destination sizing. The per-run view re-resolves in
    # _run_state_once against each run's own (possibly rewound) time.
    my $params = _resolve_effect_automation($eff, $raw_params, $time) // $raw_params;
    # An injected stateSize (owner value or the shared particle fallback) must
    # stay visible to destination sizing even when the effect declares no
    # stateSize param of its own, mirroring cpu's resolved params view.
    $raw_params->{stateSize} = $inherited_state_size
        if defined $inherited_state_size && !$declares_state_size;
    $params = { %$params, stateSize => $inherited_state_size }
        if defined $inherited_state_size && !$declares_state_size;
    _inherit_volume_size($step->{effect_id}, $eff, $params, $input_bundle);
    my $domain = $eff->{domain} || 'image';
    my $state = {
        step        => $step,
        effect_id   => $step->{effect_id},
        eff         => $eff,
        params      => $params,
        raw_params  => $raw_params,
        attachments => {},
        overlay_initialized => 0,
    };
    my $uses_self = grep {
        my $pass = $_;
        scalar grep { defined $_ && ($_ eq 'selfTex' || $_ eq 'feedback') }
            values %{ $pass->{inputs} || {} };
    } @{ $eff->{passes} || [] };
    if ($uses_self) {
        $state->{self_tex} = _destination($eff, 'outputTex', $params, $width, $height);
        $state->{self_tex}->clear;
    }
    return $state;
}

sub _particle_definition_state {
    my ($name, $states) = @_;
    for my $state (@$states) {
        return $state if exists(($state->{eff}{textures} || {})->{$name});
    }
    return undef;
}

sub _particle_destination {
    my ($name, $referencing_state, $states, $width, $height) = @_;
    my $owner = _particle_definition_state($name, $states);
    return _destination($owner->{eff}, $name, $owner->{params}, $width, $height) if $owner;
    my %format = (
        global_xyz       => 'rgba32f',
        global_vel       => 'rgba32f',
        global_rgba      => 'rgba8',
        global_life_data => 'rgba16f',
    );
    my $fallback = {
        textures => {
            $name => {
                width  => { param => 'stateSize', default => 256 },
                height => { param => 'stateSize', default => 256 },
                format => $format{$name} || 'rgba16f',
            },
        },
    };
    return _destination($fallback, $name, $referencing_state->{params}, $width, $height);
}

sub _is_shared_group_resource {
    my ($eff, $name) = @_;
    my $legacy_1x = defined Math::Fractal::Noisemaker::Legacy1x::current_edition() ? 1 : 0;
    return shared_global_texture($eff, $name, $legacy_1x);
}

sub _output_destination {
    my ($name, $state, $states, $width, $height, $pass, $resources) = @_;
    return (_is_shared_group_resource($state->{eff}, $name) && $name ne 'global_accum')
        ? _particle_destination($name, $state, $states, $width, $height)
        : _destination($state->{eff}, $name, $state->{params}, $width, $height, $pass, $resources);
}

sub _output_format {
    my ($name, $state, $states) = @_;
    if (_is_shared_group_resource($state->{eff}, $name) && $name ne 'global_accum') {
        my $owner = _particle_definition_state($name, $states);
        return _format_for($owner->{eff}, $name) if $owner;
        return 'rgba32f' if $name eq 'global_xyz' || $name eq 'global_vel';
        return 'rgba8' if $name eq 'global_rgba';
        return 'rgba16f';
    }
    return _format_for($state->{eff}, $name);
}

sub _resolve_particle_input {
    my ($name, $state, $states, $group_resources, $width, $height) = @_;
    if (!defined $group_resources->{$name}) {
        $group_resources->{$name} = _particle_destination($name, $state, $states, $width, $height);
        $group_resources->{$name}->clear;
    }
    return $group_resources->{$name};
}

sub _store_output {
    my ($name, $surface, $state, $group_resources) = @_;
    if (_is_shared_group_resource($state->{eff}, $name)) {
        $group_resources->{$name} = $surface;
    }
    else {
        $state->{attachments}{$name} = $surface;
    }
}

sub _pass_is_active {
    my ($pass, $uniforms) = @_;
    my $conditions = $pass->{conditions} || return 1;
    for my $entry (@{ $conditions->{runIf} || [] }) {
        return 0 if 0 + ($uniforms->{ $entry->{uniform} } || 0) != 0 + $entry->{equals};
    }
    for my $entry (@{ $conditions->{skipIf} || [] }) {
        return 0 if 0 + ($uniforms->{ $entry->{uniform} } || 0) == 0 + $entry->{equals};
    }
    return 1;
}

sub _repeat_count {
    my ($pass, $uniforms) = @_;
    my $repeat = $pass->{repeat};
    $repeat = defined $repeat && !ref $repeat && $repeat !~ /^-?\d+(?:\.\d+)?$/
        ? (defined $uniforms->{$repeat} ? $uniforms->{$repeat} : 1)
        : (defined $repeat ? $repeat : 1);
    $repeat = int($repeat);
    return $repeat > 0 ? $repeat : 0;
}

sub _pass_uniforms {
    my ($pass, $base, $params, $effect_id) = @_;
    my %uniforms = %$base;
    for my $name (sort keys %{ $pass->{uniforms} || {} }) {
        my $source = $pass->{uniforms}{$name};
        if (!ref $source && exists $params->{$source}) {
            $uniforms{$name} = $params->{$source};
        }
        elsif (!ref $source && exists $base->{$source}) {
            $uniforms{$name} = $base->{$source};
        }
        elsif (!(defined $source && !ref $source && $source eq $name && exists $uniforms{$name})) {
            $uniforms{$name} = $source;
        }
    }
    for my $name (sort keys %{ $pass->{defines} || {} }) {
        $uniforms{$name} = $pass->{defines}{$name};
    }
    return _with_rotation_radians($effect_id, \%uniforms);
}

sub _initialize_overlay {
    my ($state, $inputs, $width, $height) = @_;
    return if $state->{overlay_initialized}++;
    my $effect_id = $state->{effect_id};
    return unless Math::Fractal::Noisemaker::OverlayGen::is_overlay_effect($effect_id);
    my %produced;
    $produced{$_} = 1 for map { values %{ $_->{outputs} || {} } } @{ $state->{eff}{passes} || [] };
    return if $produced{overlayTex} || exists $inputs->{overlayTex};
    my %gen = map { $_ => $state->{params}{$_} } grep { exists $state->{params}{$_} } qw(seed density);
    $state->{attachments}{overlayTex} =
        Math::Fractal::Noisemaker::OverlayGen::render_worm_overlay($effect_id, $width, $height, \%gen);
}

sub _ensure_iteration_scratch {
    my ($state, $inputs, $width, $height) = @_;
    for my $name (sort keys %{ $state->{eff}{textures} || {} }) {
        next if _is_shared_group_resource($state->{eff}, $name);
        next if defined $state->{attachments}{$name} || defined $inputs->{$name};
        $state->{attachments}{$name} = _destination($state->{eff}, $name, $state->{params}, $width, $height);
        $state->{attachments}{$name}->clear;
    }
}

sub _seed_typed_inputs {
    my ($state, $input_bundle, $effective_inputs, $width, $height) = @_;
    for my $name (sort keys %{ $state->{eff}{params} || {} }) {
        my $spec = $state->{eff}{params}{$name};
        next unless ref $spec eq 'HASH';
        my $type = $spec->{type} || '';
        next unless $type eq 'volume' || $type eq 'geometry';
        my $input = $type eq 'volume' ? $input_bundle->{volume} : $input_bundle->{geometry};
        if (defined $input) {
            $effective_inputs->{$name} = $input;
            next;
        }
        if (defined $state->{attachments}{$name}) {
            $effective_inputs->{$name} = $state->{attachments}{$name};
            next;
        }
        my $output_name = $type eq 'volume'
            ? $state->{eff}{outputTex3d} : $state->{eff}{outputGeo};
        die "$state->{effect_id} parameter \"$name\" requires a $type input\n"
            unless defined $output_name
                && exists(($state->{eff}{textures} || {})->{$output_name});
        my $surface = _destination(
            $state->{eff}, $output_name, $state->{params}, $width, $height,
        );
        $surface->clear;
        $state->{attachments}{$name} = $surface;
        $effective_inputs->{$name} = $surface;
    }
}

# Reactive (MIDI/audio) effects read the external-input uniforms; mesh effects
# read the global_mesh0_* data textures (renderer.js REACTIVE_EFFECT_IDS and
# MESH_TEX_WIDTH/HEIGHT).
my %REACTIVE_EFFECT_IDS = map { $_ => 1 } qw(synth/roll synth/scope synth/spectrum);
my ($MESH_TEX_WIDTH, $MESH_TEX_HEIGHT) = (256, 256);

# Port of renderer.js bindExternalInputs. The 128-float audio arrays and the
# MIDI clock counter bind only for the reactive effects, zeros when no state is
# supplied (GLSL uniform arrays start zeroed), and the packed note grid uploads
# as a 128x16 RGBA data texture. Mesh textures bind from external_inputs
# meshData, the packed RGBA arrays the upstream uploadMeshData path feeds.
sub _bind_external_inputs {
    my ($state, $uniforms, $textures, $external_inputs) = @_;
    $external_inputs ||= {};
    my %pass_inputs = map { $_ => 1 } grep { defined }
        map { values %{ $_->{inputs} || {} } } @{ $state->{eff}{passes} || [] };
    if ($REACTIVE_EFFECT_IDS{ $state->{effect_id} }) {
        my ($midi, $audio) = @$external_inputs{qw(midiState audioState)};
        $uniforms->{midiClockCount} = $midi ? $midi->clock_count : 0;
        $uniforms->{audioWaveform}  = $audio ? $audio->waveform : [(0.0) x 128];
        $uniforms->{audioSpectrum}  = $audio ? $audio->spectrum : [(0.0) x 128];
        if ($pass_inputs{midiNoteGrid}) {
            my $grid = $midi ? $midi->note_grid : [(0.0) x (128 * 16 * 4)];
            $textures->{midiNoteGrid} = external_data_surface($grid, 128, 16);
        }
    }
    my @mesh = grep { /\Aglobal_mesh0_/ } sort keys %pass_inputs;
    return unless @mesh;
    # With no meshData, bind the zero mesh upstream samples before an upload.
    my $mesh = ($external_inputs->{meshData} ||= empty_mesh_data());
    my $tex_width  = $mesh->{texWidth}  // $MESH_TEX_WIDTH;
    my $tex_height = $mesh->{texHeight} // $MESH_TEX_HEIGHT;
    my %source = (
        global_mesh0_positions => 'positionData',
        global_mesh0_normals   => 'normalData',
        global_mesh0_uvs       => 'uvData',
    );
    for my $name (grep { $source{$_} } @mesh) {
        $textures->{$name} = external_data_surface($mesh->{ $source{$name} }, $tex_width, $tex_height);
    }
}

# A declared texture that one pass consumes before a later pass produces it, and
# whose name starts with an underscore (synth/roll's _rollFb), starts cleared
# (renderer.js initializeCanonicalResources).
sub _ensure_consumed_scratch {
    my ($state, $inputs, $width, $height) = @_;
    my (%produced, %consumed);
    for my $pass (@{ $state->{eff}{passes} || [] }) {
        $produced{$_} = 1 for grep { defined } values %{ $pass->{outputs} || {} };
        $consumed{$_} = 1 for grep { defined } values %{ $pass->{inputs} || {} };
    }
    for my $name (sort keys %{ $state->{eff}{textures} || {} }) {
        next unless $name =~ /\A_/ && $produced{$name} && $consumed{$name};
        next if defined $state->{attachments}{$name} || defined $inputs->{$name};
        $state->{attachments}{$name} = _destination($state->{eff}, $name, $state->{params}, $width, $height);
        $state->{attachments}{$name}->clear;
    }
}

sub _run_state_once {
    my ($state, $inputs, $states, $group_resources, %opt) = @_;
    my ($width, $height, $seed, $time) = @opt{qw(width height seed time)};
    my $input_bundle = $opt{input_bundle} || _chain_bundle($inputs->{inputTex});
    my $blank = Math::Fractal::Noisemaker::Surface->new(1, 1);
    # Automation-driven params (`osc(...)`) re-resolve against this run's own
    # normalized time: the iteration loop rewinds time to emulate the upstream
    # frames the persistent-texture feedback accumulated, so an osc param must
    # read the same per-iteration time the kernels receive. Programs without
    # automation keep their exact params identity and byte-identical path.
    if (defined(my $refreshed = _resolve_effect_automation($state->{eff}, $state->{raw_params}, $time))) {
        _inherit_volume_size($state->{effect_id}, $state->{eff}, $refreshed, $input_bundle);
        $state->{params} = $refreshed;
    }
    my ($effect_uniforms, $surface_params) =
        _effect_bindings($state->{eff}, $state->{params}, $inputs, $blank);
    my %effective_inputs = (%$inputs, %$surface_params);
    $effective_inputs{inputTex3d} = $input_bundle->{volume} if defined $input_bundle->{volume};
    $effective_inputs{inputGeo}   = $input_bundle->{geometry} if defined $input_bundle->{geometry};
    _seed_typed_inputs($state, $input_bundle, \%effective_inputs, $width, $height);
    _initialize_overlay($state, \%effective_inputs, $width, $height);
    _ensure_iteration_scratch($state, \%effective_inputs, $width, $height) if $opt{iterated};
    _ensure_consumed_scratch($state, \%effective_inputs, $width, $height);
    my $uniforms = _canonical_uniforms(
        $width, $height, $time, $seed, $effect_uniforms,
        $opt{frame}, $opt{delta_time}, $width, $height, $opt{view_globals},
    );
    $uniforms->{data} = _remap_uniform_data($uniforms, $width, $height)
        if $state->{effect_id} eq 'synth/remap';
    my %external_textures;
    _bind_external_inputs($state, $uniforms, \%external_textures, $opt{external_inputs});
    $effective_inputs{$_} //= $external_textures{$_} for keys %external_textures;
    my $runtime = Math::Fractal::Noisemaker::Runtime->new;
    my $result;
    my $last_output;
    my $external_tex = $state->{eff}{externalTexture};

    for my $pass (@{ $state->{eff}{passes} || [] }) {
        next unless _pass_is_active($pass, $uniforms);
        my $repeat = _repeat_count($pass, $uniforms);
        next unless $repeat;
        for (1 .. $repeat) {
            my %textures;
            my %shared_res = map {
                _is_shared_group_resource($state->{eff}, $_) ? ($_ => $group_resources->{$_}) : ()
            } keys %$group_resources;
            my %resources = (%effective_inputs, %shared_res, %{ $state->{attachments} });
            for my $sampler (sort keys %$surface_params) {
                my $surface = $surface_params->{$sampler};
                $surface->filter((defined $external_tex && $sampler eq $external_tex) ? 'linear' : 'nearest');
                $textures{$sampler} = $surface;
            }
            for my $sampler (sort keys %{ $pass->{inputs} || {} }) {
                my $source = $pass->{inputs}{$sampler};
                my $surface;
                if (defined $source && exists $external_textures{$source}) {
                    $surface = $external_textures{$source};
                }
                elsif (_is_shared_group_resource($state->{eff}, $source)) {
                    $surface = $source eq 'global_accum'
                        ? $group_resources->{$source}
                        : _resolve_particle_input($source, $state, $states, $group_resources, $width, $height);
                }
                elsif (defined $source && ($source eq 'selfTex' || $source eq 'feedback')) {
                    $surface = $state->{self_tex} || $blank;
                }
                else {
                    $surface = $state->{attachments}{$source}
                        || $effective_inputs{$source}
                        || $effective_inputs{$sampler};
                }
                die "$state->{effect_id} pass '$pass->{name}' requires texture \"$source\"\n"
                    unless defined $surface;
                $surface->filter((defined $external_tex && $sampler eq $external_tex) ? 'linear' : 'nearest');
                $textures{$sampler} = $surface;
            }

            my $compiled = $pass->{drawMode} ? undef : _kernel_for($pass->{key});
            my @output_variables =
                $compiled && ($pass->{drawBuffers} || 0) >= 2 && ref $compiled->{output_names} eq 'ARRAY'
                ? @{ $compiled->{output_names} }
                : (sort keys %{ $pass->{outputs} || {} });
            die "$state->{effect_id} pass '$pass->{name}' has no fragment output\n"
                unless @output_variables;
            my @output_names = map {
                defined $pass->{outputs}{$_}
                    ? $pass->{outputs}{$_}
                    : die "$state->{effect_id} pass '$pass->{name}' has no destination for output '$_'\n"
            } @output_variables;
            my @destinations = map {
                _output_destination($_, $state, $states, $width, $height, $pass, \%resources)
            } @output_names;
            # Stamp each destination with its attachment format (the counterpart
            # of the oracle's canonicalDestination surface.format), so draw ops
            # can match the attachment's write semantics (e.g. rgba16f additive
            # blending truncates to half float on every write).
            for my $index (0 .. $#destinations) {
                $destinations[$index]->format(_output_format($output_names[$index], $state, $states));
            }
            my ($dest_width, $dest_height) = ($destinations[0]->width, $destinations[0]->height);
            for my $destination (@destinations) {
                die "$state->{effect_id} pass '$pass->{name}' MRT destinations must share dimensions\n"
                    if $destination->width != $dest_width || $destination->height != $dest_height;
            }
            my $pass_uniforms = _pass_uniforms($pass, $uniforms, $state->{params}, $state->{effect_id});
            # The oracle binds resolution from the destination but keeps
            # aspectRatio/aspect/aspectInv/invFullResolution canonical (the
            # full image's aspect and dimensions), so only resolution moves.
            # Upstream binds the canvas size as `resolution` to every pass; the pixel
            # loop still covers the state-sized MRT destinations.
            $pass_uniforms->{resolution} = [0.0 + $width, 0.0 + $height];

            if (($pass->{drawMode} || '') eq 'triangles') {
                # CPU triangle-mesh rasterizer (render/meshRender): the fresh
                # destination seeds from the prior same-name attachment (the
                # clear pass output) or stays cleared, then the adapter
                # rasterizes the external mesh data.
                my $adapter = Math::Fractal::Noisemaker::MeshRender::get_adapter(
                    $state->{effect_id}, $pass->{program});
                die "Missing CPU mesh adapter \"$state->{effect_id}:$pass->{program}\"\n"
                    unless ref $adapter eq 'CODE';
                my $previous = $state->{attachments}{ $output_names[0] };
                @{ $destinations[0]->data } = @{ $previous->data }
                    if defined $previous && @{ $previous->data } == @{ $destinations[0]->data };
                $adapter->({
                    uniforms        => $pass_uniforms,
                    destination     => $destinations[0],
                    external_inputs => $opt{external_inputs},
                });
            }
            elsif ($pass->{drawMode}) {
                my $draw_op = Math::Fractal::Noisemaker::DrawOps::get_draw_op(
                    $state->{effect_id}, $pass->{program});
                die "Missing CPU scatter adapter '$state->{effect_id}:$pass->{program}'\n"
                    unless ref $draw_op eq 'CODE';
                my $previous = _is_shared_group_resource($state->{eff}, $output_names[0])
                    ? $group_resources->{ $output_names[0] }
                    : $state->{attachments}{ $output_names[0] };
                @{ $destinations[0]->data } = @{ $previous->data }
                    if defined $previous && @{ $previous->data } == @{ $destinations[0]->data };
                $draw_op->({
                    pass        => $pass,
                    uniforms    => $pass_uniforms,
                    inputs      => \%textures,
                    destination => $destinations[0],
                    params      => $state->{params},
                });
            }
            else {
                my $kernel = $compiled->{kernel};
                my $adapter = Math::Fractal::Noisemaker::Adapters::get_adapter(
                    $state->{effect_id}, $pass->{program});
                $kernel = $adapter->($runtime, $compiled) if $adapter;
                my $ctx = Math::Fractal::Noisemaker::Ctx->new(
                    rt         => $runtime,
                    uniforms   => $pass_uniforms,
                    textures   => \%textures,
                    resolution => [0.0 + $dest_width, 0.0 + $dest_height],
                    time       => $time,
                    seed       => $seed,
                    blank      => $blank,
                );
                if (@destinations > 1) {
                    run_pass_mrt($kernel, $ctx, \@destinations);
                }
                else {
                    $destinations[0] = $compiled->{uses_derivatives}
                        ? run_pass_deriv($kernel, $ctx, $dest_width, $dest_height)
                        : run_pass($kernel, $ctx, $dest_width, $dest_height);
                }
            }
            for my $index (0 .. $#destinations) {
                quantize_texture($destinations[$index], _output_format($output_names[$index], $state, $states));
                _store_output($output_names[$index], $destinations[$index], $state, $group_resources);
            }
            $result = $destinations[-1];
            $last_output = $result;
        }
    }

    my %resources = (%{ $state->{attachments} }, %$group_resources);
    my $domain = $state->{eff}{domain} || 'image';
    my $is_volume_domain = $domain =~ /\Avolume-/ ? 1 : 0;
    my $image = defined $state->{eff}{outputTex}
        ? _bundle_output($state->{eff}{outputTex}, $input_bundle->{image}, \%resources)
        : ($resources{outputTex} || ($is_volume_domain ? $input_bundle->{image} : $last_output));
    my $volume = _bundle_output($state->{eff}{outputTex3d}, $input_bundle->{volume}, \%resources);
    my $geometry = _bundle_output($state->{eff}{outputGeo}, $input_bundle->{geometry}, \%resources);
    my $volume_size = $domain eq 'volume-generator'
        ? ($state->{params}{volumeSize} // (defined $volume ? $volume->width : undef))
        : ($input_bundle->{volumeSize} // $state->{params}{volumeSize}
            // (defined $volume ? $volume->width : undef));
    die "$state->{effect_id} did not produce outputTex3d\n"
        if $is_volume_domain && !defined $volume && $domain ne 'volume-renderer';
    if (defined $volume && ($domain eq 'volume-generator' || $domain eq 'volume-filter')) {
        my $expected_height = $volume_size * $volume_size;
        die "$state->{effect_id} volume atlas expected ${volume_size}x${expected_height}, received "
            . $volume->width . 'x' . $volume->height . "\n"
            if $volume->width != $volume_size || $volume->height != $expected_height;
    }
    $result = ($opt{input_was_bundle} || $is_volume_domain)
        ? {
            image => $image, volume => $volume, geometry => $geometry,
            volumeSize => $volume_size,
        }
        : $image;
    die "$state->{effect_id} did not produce outputTex\n"
        if !defined $image && $domain ne 'volume-generator' && $domain ne 'volume-filter';
    if ($state->{self_tex}) {
        unless (@{ $state->{self_tex}->data } == @{ $image->data }) {
            my $self_size = $state->{self_tex}->width . 'x' . $state->{self_tex}->height;
            my $output_size = $image->width . 'x' . $image->height;
            die "$state->{effect_id} selfTex ($self_size) must match the step's output ($output_size)\n";
        }
        @{ $state->{self_tex}->data } = @{ $image->data };
    }
    return $result;
}

sub _zero_iteration_output {
    my ($input, $width, $height, $state) = @_;
    if (_is_chain_bundle($input)) {
        return {
            image => defined $input->{image} ? $input->{image}->clone : undef,
            volume => defined $input->{volume} ? $input->{volume}->clone : undef,
            geometry => defined $input->{geometry} ? $input->{geometry}->clone : undef,
            volumeSize => $input->{volumeSize},
        };
    }
    return $input->clone if defined $input;
    if ($state && ($state->{eff}{domain} || '') eq 'volume-generator') {
        my $volume = _destination(
            $state->{eff}, $state->{eff}{outputTex3d}, $state->{params}, $width, $height,
        );
        $volume->clear;
        my $geometry;
        if (defined $state->{eff}{outputGeo} && $state->{eff}{outputGeo} ne 'inputGeo') {
            $geometry = _destination(
                $state->{eff}, $state->{eff}{outputGeo}, $state->{params}, $width, $height,
            );
            $geometry->clear;
        }
        return {
            image => undef, volume => $volume, geometry => $geometry,
            volumeSize => ($state->{params}{volumeSize} // $volume->width),
        };
    }
    return Math::Fractal::Noisemaker::Surface->new($width, $height);
}

sub render_effect {
    my ($effect_id, $params, $inputs, %opt) = @_;
    $params = {} unless defined $params;
    $inputs ||= {};
    my $width  = defined $opt{width}  ? $opt{width}  : 256;
    my $height = defined $opt{height} ? $opt{height} : 256;
    my $seed   = defined $opt{seed}   ? $opt{seed}   : 1;
    my $time   = defined $opt{time}   ? $opt{time}   : 0.0;
    my $step = { kind => 'effect', effect_id => $effect_id, params => $params, surfaces => {} };
    my $input_was_bundle = defined $inputs->{inputTex3d} || defined $inputs->{inputGeo};
    my $input_value = $input_was_bundle
        ? {
            image => $inputs->{inputTex}, volume => $inputs->{inputTex3d},
            geometry => $inputs->{inputGeo},
            volumeSize => (defined $inputs->{inputTex3d} ? $inputs->{inputTex3d}->width : undef),
        }
        : $inputs->{inputTex};
    my $input_bundle = _chain_bundle($input_value);
    my $state = _prepare_state($step, $width, $height, $seed, undef, $input_bundle, $time);
    my @states = ($state);
    my %group_resources;
    my $legacy_1x = defined $opt{legacy_1x}
        ? ($opt{legacy_1x} ? 1 : 0)
        : (defined $Math::Fractal::Noisemaker::Legacy1x::CURRENT_EDITION ? 1 : 0);
    if (!$state->{eff}{iterated}) {
        return _run_state_once(
            $state, $inputs, \@states, \%group_resources,
            width => $width, height => $height, seed => $seed, time => $time,
            frame => (defined $opt{frame} ? $opt{frame} : 0),
            delta_time => (defined $opt{delta_time} ? $opt{delta_time} : 0),
            iterated => 0, input_bundle => $input_bundle,
            input_was_bundle => $input_was_bundle,
            external_inputs => $opt{external_inputs},
            view_globals => $opt{view_globals},
        );
    }
    my $count = _group_iteration_count($state);
    return _zero_iteration_output($input_value, $width, $height, $state) unless $count > 0;
    my $result;
    for my $index (0 .. $count - 1) {
        my $iter_time = iteration_time($time, $count - 1 - $index, $legacy_1x);
        my $vg = $opt{program_camera}
            ? evaluate_program_view_globals($opt{program_camera}, $width, $height, $iter_time)
            : $opt{view_globals};
        $result = _run_state_once(
            $state, $inputs, \@states, \%group_resources,
            width => $width, height => $height, seed => $seed,
            time => $iter_time,
            frame => $index, delta_time => iteration_delta_time(), iterated => 1,
            input_bundle => $input_bundle, input_was_bundle => $input_was_bundle,
            external_inputs => $opt{external_inputs},
            view_globals => $vg,
        );
    }
    return $result;
}

# ---- Polymorphic DSL rendering (port of renderer.py render_dsl tail) ----

# Turn a compiled surface binding into a Surface (or undef for unbound):
# '@current' is the chain's current image, ['surface', 'oN'] a named surface
# that must already have been written.
sub _resolve_surface_marker {
    my ($marker, $current, $surfaces) = @_;
    return undef unless defined $marker;
    return $current if !ref $marker && $marker eq '@current';
    my $name = $marker->[1];
    my $surf = $surfaces->{$name};
    die "Surface $name has not been written\n" unless defined $surf;
    return $surf;
}

# Resolve heightTex/diffuseTex set on a particle pipeline owner (render/pointsEmit)
# so downstream behaviors inherit them when omitted without leaking overrides.
sub _particle_forwarded_surfaces {
    my ($step, $current, $surfaces) = @_;
    my $bundle = _chain_bundle($current);
    my %forwarded;
    my $step_surfaces = $step->{surfaces} || {};
    for my $name (qw(heightTex diffuseTex)) {
        next unless exists $step_surfaces->{$name};
        my $surf = _resolve_surface_marker($step_surfaces->{$name}, $bundle->{image}, $surfaces);
        $forwarded{$name} = $surf if defined $surf;
    }
    return \%forwarded;
}

# Mirror the JS renderer's per-step binding: the chain's current image is the
# effect's inputTex; each surface param is bound by param name (the path
# render_effect resolves), and external textures (imageTex/textTex/named)
# pass straight through. Explicit surface args and inline starter targets win
# over particle-forwarded surfaces; particle-forwarded surfaces win over
# default inputTex bindings.
sub _inputs_for_step {
    my ($step, $current, $surfaces, $external_textures, $particle_surfaces, $effect_def) = @_;
    my $bundle = _chain_bundle($current);
    my %inputs = %{ $external_textures || {} };
    $inputs{inputTex}   = $bundle->{image} if defined $bundle->{image};
    $inputs{inputTex3d} = $bundle->{volume} if defined $bundle->{volume};
    $inputs{inputGeo}   = $bundle->{geometry} if defined $bundle->{geometry};
    for my $pname (sort keys %{ $step->{surfaces} }) {
        my $surf = _resolve_surface_marker($step->{surfaces}{$pname}, $bundle->{image}, $surfaces);
        $inputs{$pname} = $surf if defined $surf;
    }
    if (ref $particle_surfaces eq 'HASH' && %$particle_surfaces) {
        my $def = $effect_def || (meta()->{effects} || {})->{ $step->{effect_id} // '' } || {};
        my $params_def = $def->{params} || {};
        my $explicit = ref $step->{explicit_params} eq 'HASH' ? $step->{explicit_params} : undef;
        my $inline_target = $step->{inline_surface_target};
        for my $name (qw(heightTex diffuseTex)) {
            my $pspec = $params_def->{$name};
            next unless ref $pspec eq 'HASH' && ($pspec->{type} // '') eq 'surface';
            next unless defined $particle_surfaces->{$name};
            next if defined $inline_target && $inline_target eq $name;
            if (defined $explicit) {
                next if $explicit->{$name};
            }
            elsif (exists(($step->{surfaces} || {})->{$name})) {
                next;
            }
            $inputs{$name} = $particle_surfaces->{$name};
        }
    }
    return \%inputs;
}

sub _run_effect_step {
    my ($step, $current, $surfaces, $external_textures, $width, $height, $seed, $time,
        $external_inputs, $particle_surfaces, $view_globals, $program_camera, $legacy_1x) = @_;
    my $inputs = _inputs_for_step($step, $current, $surfaces, $external_textures, $particle_surfaces);
    return render_effect(
        $step->{effect_id}, $step->{params}, $inputs,
        width => $width, height => $height, seed => $seed, time => $time,
        external_inputs => $external_inputs,
        view_globals    => $view_globals,
        program_camera  => $program_camera,
        legacy_1x       => $legacy_1x,
    );
}

# Upstream (shaders/src/runtime/pipeline.js render()) executes each pass exactly
# resolveRepeatCount(pass) times per frame — there is no group-level multiplier.
# For effects whose passes carry a `repeat` (synth/reactionDiffusion,
# synth/navierStokes, synth3d/reactionDiffusion3d) the pass repeat IS the
# per-frame iteration count, so the group loop must not multiply it again; the
# documented iterationCount:0 bypass (zero passes run) is still honored. All
# other iterated effects keep the established `iterationCount` group loop
# (filter/temporalAberration requires N=60).
sub _group_iteration_count {
    my ($state) = @_;
    my $requested = $state->{params}{iterationCount};
    my $has_repeat_pass = 0;
    for my $pass (@{ $state->{eff}{passes} || [] }) {
        my $repeat = $pass->{repeat};
        if (defined $repeat && !ref $repeat && $repeat) { $has_repeat_pass = 1; last }
    }
    return $has_repeat_pass
        ? (!defined($requested) || $requested < 1 ? (defined $requested ? $requested : 1) : 1)
        : (defined $requested ? $requested : 60);
}

sub _run_iteration_group {
    my ($group, $group_input, $surfaces, $external_textures, $width, $height, $seed, $time,
        $external_inputs, $chain_resources, $view_globals, $program_camera, $legacy_1x) = @_;
    my $group_input_bundle = _chain_bundle($group_input);
    my @states;
    # The group's stateSize owner is its pointsEmit step, which an animated
    # input generator may precede (mirrors cpu's groupOwnerStateSize).
    my $owner_state_size = group_owner_state_size($group, meta()->{effects}, \&_coerce);
    for my $index (0 .. $#{ $group->{steps} }) {
        my $state = _prepare_state(
            $group->{steps}[$index], $width, $height, $seed,
            $index == 0 ? undef : $owner_state_size, $group_input_bundle, $time,
        );
        push @states, $state;
    }
    # cpu's runIteratedGroupSync takes the iteration count from the first
    # step whose definition is iterated (the merged animated-noise3d +
    # flow3d group is owned by flow3d, not by its leading noise3d step);
    # the zero-iteration output still mirrors group.steps[0].
    my $owner_state = $states[0];
    for my $state (@states) {
        if ($state->{eff}{iterated}) { $owner_state = $state; last }
    }
    my $count = _group_iteration_count($owner_state);
    return _zero_iteration_output($group_input, $width, $height, $states[0]) unless $count > 0;

    my %group_resources;
    if ($group->{loop}) {
        my $input_image = $group_input_bundle->{image};
        if (!$input_image && ($states[0]{eff}{loopRole} // '') eq 'begin') {
            die "Loop iteration group requires a current image\n";
        }
        my $accum_w = $input_image ? $input_image->width  : $width;
        my $accum_h = $input_image ? $input_image->height : $height;
        # Upstream scopes the loop accumulator by chain (a global that different
        # effects share keeps its chain scope), so a second loop region in the
        # same chain continues the first region's feedback surface instead of a
        # zeroed one. An inherited surface of the wrong size (cannot arise in
        # one chain's image stream, but guarded) is dropped and re-created.
        my $inherited = $chain_resources ? $chain_resources->{global_accum} : undef;
        if ($inherited
            && ($inherited->width != $accum_w
                || $inherited->height != $accum_h))
        {
            delete $chain_resources->{global_accum};
            $inherited = undef;
        }
        elsif ($inherited) {
            delete $chain_resources->{global_accum};
            $group_resources{global_accum} = $inherited;
        }
        unless ($group_resources{global_accum}) {
            $group_resources{global_accum} = Math::Fractal::Noisemaker::Surface->new(
                $accum_w, $accum_h,
            );
            $group_resources{global_accum}->clear;
        }
    }
    my $last;
    for my $iteration (0 .. $count - 1) {
        my $iter_time = iteration_time($time, $count - 1 - $iteration, $legacy_1x);
        my $iter_vg = $program_camera
            ? evaluate_program_view_globals($program_camera, $width, $height, $iter_time)
            : $view_globals;
        my $step_input = $group_input;
        my $particle_surfaces;
        for my $state (@states) {
            my $is_particle_owner = exists(($state->{eff}{textures} || {})->{global_xyz}) ? 1 : 0;
            if ($is_particle_owner) {
                $particle_surfaces = _particle_forwarded_surfaces($state->{step}, $step_input, $surfaces);
            }
            my $inherited = $is_particle_owner ? undef : $particle_surfaces;
            my $inputs = _inputs_for_step(
                $state->{step}, $step_input, $surfaces, $external_textures, $inherited, $state->{eff});
            my $step_input_bundle = _chain_bundle($step_input);
            $step_input = _run_state_once(
                $state, $inputs, \@states, \%group_resources,
                width => $width, height => $height, seed => $seed,
                time => $iter_time,
                frame => $iteration, delta_time => iteration_delta_time(), iterated => 1,
                input_bundle => $step_input_bundle,
                input_was_bundle => _is_chain_bundle($step_input),
                external_inputs => $external_inputs,
                view_globals => $iter_vg,
            );
        }
        $last = $step_input;
    }
    # The loop accumulator is chain-scoped: hand it to the chain's next loop
    # region instead of dropping it with the group's other scratch resources
    # (cpu's finishGroupResources).
    if ($chain_resources && defined(my $accum = $group_resources{global_accum})) {
        $chain_resources->{global_accum} = $accum;
        delete $group_resources{global_accum};
    }
    return $last;
}

# Runs one compiled chain and returns its final value. A step's `inline_chains`
# (chain arguments such as `tex: solid(color: #f00)`) run before the iteration
# group that holds the step, and each writes the hidden surface that the step's
# argument names. Upstream compiles those chains into steps directly ahead of
# the consuming effect; they read nothing that the group itself writes.
sub _run_chain {
    my ($chain, $surfaces, $external_textures, $width, $height, $seed, $time,
        $external_inputs, $view_globals, $program_camera, $legacy_1x) = @_;
    # The chain-scoped resource map carries the loop accumulator across the
    # chain's loop regions, matching upstream's chain-scoped shared globals.
    # Each inline chain argument is its own chain scope (a fresh map inside
    # the recursive call).
    my %chain_resources;
    my $current;
    my $effects = meta()->{effects};
    my $step_iteration_count = sub {
        my ($step) = @_;
        return 0 unless ($step->{kind} // '') eq 'effect';
        my $eff = $effects->{ $step->{effect_id} // '' } || {};
        my $spec = ($eff->{params} || {})->{iterationCount};
        return 0 unless ref $spec eq 'HASH';
        my $resolved = _resolve_effect_automation($eff, $step->{params} || {}, $time);
        my $raw = defined $resolved ? $resolved->{iterationCount} : ($step->{params} || {})->{iterationCount};
        return _coerce($spec, $raw);
    };
    for my $group (@{ compute_iteration_groups(
        $chain->{steps}, $effects, legacy_1x => $legacy_1x, iteration_count => $step_iteration_count
    ) }) {
        my $step = @{ $group->{steps} } == 1 ? $group->{steps}[0] : undef;
        if ($step && $step->{kind} eq 'read') {
            $current = $surfaces->{ $step->{surface} };
            die "Surface $step->{surface} has not been written\n" unless defined $current;
        }
        elsif ($step && $step->{kind} eq 'write') {
            my $image = _chain_bundle($current)->{image};
            die "write($step->{surface}) requires a current image\n" unless defined $image;
            $surfaces->{ $step->{surface} } = $image;
        }
        elsif ($step && $step->{kind} eq 'write3d') {
            # Upstream `write3d` stores the current bundle's volume and geometry
            # under the two surface names (`none` stores nothing) and passes the
            # chain through.
            my $bundle = _chain_bundle($current);
            if ($step->{volume} ne 'none' && defined $bundle->{volume}) {
                $surfaces->{ $step->{volume} } = $bundle->{volume};
            }
            if ($step->{geometry} ne 'none' && defined $bundle->{geometry}) {
                $surfaces->{ $step->{geometry} } = $bundle->{geometry};
            }
        }
        elsif ($step && $step->{kind} eq 'read3d') {
            # Upstream `read3d` starts a chain bundle from a stored volume and
            # geometry. Both names are required to exist, per the JS surface IO
            # contract.
            my $volume = $surfaces->{ $step->{volume} };
            die "Surface $step->{volume} has not been written\n" unless defined $volume;
            my $geometry = defined $step->{geometry} ? $surfaces->{ $step->{geometry} } : undef;
            $current = {
                image      => undef,
                volume     => $volume,
                geometry   => $geometry,
                volumeSize => $volume->{width},
            };
        }
        else {
            # The group's effect steps render their inline chains first: each
            # writes the hidden surface the consuming step's argument names
            # (upstream runs step.inlineChains ahead of the iteration group).
            for my $group_step (@{ $group->{steps} }) {
                for my $inline (@{ $group_step->{inline_chains} || [] }) {
                    my $value = _run_chain(
                        $inline->{chain}, $surfaces, $external_textures,
                        $width, $height, $seed, $time, $external_inputs,
                        $view_globals, $program_camera, $legacy_1x,
                    );
                    $surfaces->{ $inline->{surface} } = _chain_bundle($value)->{image};
                }
            }
            if ($group->{iterated}) {
                $current = _run_iteration_group(
                    $group, $current, $surfaces, $external_textures,
                    $width, $height, $seed, $time, $external_inputs,
                    \%chain_resources, $view_globals, $program_camera, $legacy_1x,
                );
            }
            else {
                my $particle_surfaces;
                for my $group_step (@{ $group->{steps} }) {
                    my $def = (meta()->{effects} || {})->{ $group_step->{effect_id} // '' } || {};
                    my $is_particle_owner = exists(($def->{textures} || {})->{global_xyz}) ? 1 : 0;
                    if ($is_particle_owner) {
                        $particle_surfaces = _particle_forwarded_surfaces($group_step, $current, $surfaces);
                    }
                    my $inherited = $is_particle_owner ? undef : $particle_surfaces;
                    $current = _run_effect_step($group_step, $current, $surfaces, $external_textures,
                        $width, $height, $seed, $time, $external_inputs, $inherited,
                        $view_globals, $program_camera, $legacy_1x);
                }
            }
        }
    }
    return $current;
}

# Render a Polymorphic DSL program on the CPU — the Perl counterpart of
# noisemaker-cpu's CpuRenderer.render(). Compiles the program to a plan, then
# threads each chain's `current` surface through read/write/effect steps over
# a named-surface map (o0..o7), running one render_effect per effect step.
sub render_dsl {
    my ($source, %opt) = @_;
    my $width  = defined $opt{width}  ? $opt{width}  : 512;
    my $height = defined $opt{height} ? $opt{height} : 512;
    my $seed   = defined $opt{seed}   ? $opt{seed}   : 1;
    my $time   = defined $opt{time}   ? $opt{time}   : 0.0;
    my $external_textures = $opt{external_textures};
    my $external_inputs = $opt{external_inputs};
    my %surfaces = %{ $opt{seed_surfaces} || {} };

    my $ast = Math::Fractal::Noisemaker::DSL::parse_dsl($source);
    if (defined $ast->{shaders}) {
        my %resolve_opt;
        $resolve_opt{provider} = $opt{legacy_shaders_provider}
            if exists $opt{legacy_shaders_provider};
        my $edition = Math::Fractal::Noisemaker::Legacy1x::resolve($ast->{shaders}, %resolve_opt);
        die "Legacy 1.x shader edition '$ast->{shaders}' is unavailable\n" unless defined $edition;
        return Math::Fractal::Noisemaker::Legacy1x::with_edition($edition, sub {
            my $plan = compile_dsl($source, $edition->{effects}, { legacy_shaders_provider => sub { $edition } });
            my $vg = evaluate_program_view_globals($plan->{camera}, $width, $height, $time);
            for my $chain (@{ $plan->{chains} }) {
                _run_chain($chain, \%surfaces, $external_textures, $width, $height, $seed, $time,
                    $external_inputs, $vg, $plan->{camera}, 1);
            }
            my $rendered = $surfaces{ $plan->{render_surface} };
            die "Surface $plan->{render_surface} has not been written\n" unless defined $rendered;
            return $rendered;
        });
    }

    my $plan = compile_dsl($source, meta()->{effects});
    my $vg = evaluate_program_view_globals($plan->{camera}, $width, $height, $time);
    for my $chain (@{ $plan->{chains} }) {
        _run_chain($chain, \%surfaces, $external_textures, $width, $height, $seed, $time,
            $external_inputs, $vg, $plan->{camera}, 0);
    }
    my $rendered = $surfaces{ $plan->{render_surface} };
    die "Surface $plan->{render_surface} has not been written\n" unless defined $rendered;
    return $rendered;
}

# Pass an isolated sink failure to the sink that threw it. A sink opts in
# with an optional onError(error) method (on_error is the snake_case alias),
# for example to end an output whose new size it cannot send. Rendering and
# the other sinks continue either way.
sub _report_sink_error {
    my ($error, $sink) = @_;
    return unless defined $sink && blessed $sink;
    my $method = $sink->can('onError')  ? 'onError'
               : $sink->can('on_error') ? 'on_error'
               :                          undef;
    $sink->$method($error) if defined $method;
}

# Stateful renderer facade for output sinks and bounded frame export.
sub new {
    my ($class, %options) = @_;
    return bless {
        sink_manager => Math::Fractal::Noisemaker::SinkManager->new(
            # A caller-supplied on_sink_error keeps the older behaviour; by
            # default each sink receives its own isolated errors.
            on_error => exists $options{on_sink_error}
                ? $options{on_sink_error}
                : \&_report_sink_error,
        ),
        sink_descriptor => {
            width => 0, height => 0, format => 'rgba8unorm',
            colorSpace => 'srgb', alphaMode => 'straight', fps => 60,
        },
        sinks_configured => 0,
    }, $class;
}

sub sink_manager { $_[0]{sink_manager} }

sub key_of {
    my ($class_or_self, $step, $step_index) = @_;
    return undef unless ref $step eq 'HASH' && ($step->{kind} // '') eq 'effect';
    my $element_id = $step->{element_id};
    if (defined $element_id && !ref $element_id && $element_id ne '') {
        my $op = $step->{effect_id};
        if (defined $op) {
            (my $dotted = $op) =~ s{/}{.}g;
            return "id_${element_id}\@${dotted}";
        }
        return "id_${element_id}";
    }
    return "node_${step_index}";
}

sub state_keys_of {
    my ($self, $step, $step_index, $effect_spec) = @_;
    my $prefix = $self->key_of($step, $step_index);
    return undef unless defined $prefix;
    my $spec = defined $effect_spec ? $effect_spec : (meta()->{effects} || {})->{ $step->{effect_id} // '' };
    return {} unless ref $spec eq 'HASH';
    my %keys;
    for my $tex_name (keys %{ $spec->{textures} || {} }) {
        $keys{$tex_name} = "${prefix}_${tex_name}";
    }
    return \%keys;
}

sub add_sink {
    my ($self, $sink) = @_;
    return $self->{sink_manager}->add($sink);
}

sub should_defer_render {
    my ($self) = @_;
    return $self->{sink_manager}->should_defer_render;
}
*shouldDeferRender = \&should_defer_render;

sub create_frame_export_queue {
    my ($self, %options) = @_;
    return Math::Fractal::Noisemaker::FrameExportQueue->new(
        Math::Fractal::Noisemaker::CpuFrameExportAdapter->new,
        %options,
    );
}

sub _configure_sinks {
    my ($self, $width, $height) = @_;
    my $descriptor = $self->{sink_descriptor};
    return if $self->{sinks_configured}
        && $descriptor->{width} == $width
        && $descriptor->{height} == $height;
    $descriptor->{width} = $width;
    $descriptor->{height} = $height;
    $self->{sinks_configured} = 1;
    $self->{sink_manager}->configure($descriptor);
}

sub _validated_render_options {
    my (%options) = @_;
    my $width  = defined $options{width}  ? $options{width}  : 512;
    my $height = defined $options{height} ? $options{height} : 512;
    my $seed   = defined $options{seed}   ? $options{seed}   : 1;
    my $time   = defined $options{time}   ? $options{time}   : 0;
    die "width must be a positive integer\n"
        unless $width =~ /^\d+$/ && $width > 0;
    die "height must be a positive integer\n"
        unless $height =~ /^\d+$/ && $height > 0;
    die "time must be finite\n"
        unless looks_like_number($time) && POSIX::isfinite(0 + $time);
    die "seed must be an integer\n"
        unless looks_like_number($seed) && POSIX::isfinite(0 + $seed) && $seed == int($seed);
    return ($width, $height, $seed, $time);
}

sub render {
    my ($self, $source, %options) = @_;
    my ($width, $height, $seed, $time) = _validated_render_options(%options);
    $self->_configure_sinks($width, $height);
    my %render_options = (width => $width, height => $height, seed => $seed, time => $time);
    $render_options{external_textures} = $options{external_textures}
        if exists $options{external_textures};
    $render_options{seed_surfaces} = $options{seed_surfaces}
        if exists $options{seed_surfaces};
    $render_options{external_inputs} = $options{external_inputs}
        if exists $options{external_inputs};
    my $result = render_dsl($source, %render_options);
    my $timestamp = defined $options{presentation_timestamp}
        ? $options{presentation_timestamp}
        : clock_gettime(CLOCK_MONOTONIC()) * 1000;
    $self->{sink_manager}->submit($result, $timestamp);
    return $result;
}

sub dispose {
    my ($self) = @_;
    $self->{sink_manager}->close;
}

1;

__END__

=head1 NAME

Math::Fractal::Noisemaker::Renderer - render effects and shader compositions

=head1 SYNOPSIS

    use Math::Fractal::Noisemaker::Renderer qw(render_effect render_dsl meta);

    my $image = render_effect('synth/solid', {color => '#4080c0'}, undef,
        width => 32, height => 32);
    my $inverse = render_effect('filter/invert', {}, {inputTex => $image},
        width => 32, height => 32);
    my $composed = render_dsl(
        "search synth, filter\nsolid(color: #4080c0).invert().write(o0)\nrender(o0)",
        width => 32, height => 32,
    );

=head1 FUNCTIONS

Functions are exported only on request. Rendering is synchronous and returns
a L<Math::Fractal::Noisemaker::Surface> for image effects and complete DSL programs.
Failures throw exceptions. Underscore-prefixed functions are private.

=head2 render_effect($id, $parameters, $inputs, %options)

C<$id> is a catalog ID such as C<synth/noise> or C<filter/invert>.
C<$parameters> is a hash reference of effect parameters; C<undef> means defaults.
Unknown names and malformed values are errors. An individual C<undef> value
also requests its catalog default. Numbers must be finite and within the
parameter's declared C<min> and C<max>; integers must be integral. Named
dropdown choices must exist in the metadata; qualified names
such as C<noise.simplex> use their final component. Booleans accept 0, 1,
JSON booleans, or the strings true/false, yes/no, and on/off. Colors accept
C<#RGB>, C<#RRGGBB>, C<#RRGGBBAA>, or arrays of three or four finite components.
Vectors and matrices accept arrays or comma-separated component strings.

C<$inputs> is a hash reference of borrowed C<Surface> objects, or C<undef>.
C<inputTex> is the primary filter input. Mixer surface parameters are bound
here by parameter name, uniform name, or texture name. External media uses the
effect's C<externalTexture> metadata key. Do not place surfaces in C<$parameters>.
Missing texture bindings sample a blank surface. Do not mutate an input during
rendering; returned surfaces may alias inputs in zero-iteration/pass-through cases.

Options are C<width> and C<height> (positive integers, default 256 each),
C<seed> (default 1), C<time> (default 0), C<external_inputs> (see
C<render_dsl> below), and, for non-iterated effects, C<frame> and C<delta_time>
(default 0). The render seed fills an effect's
C<seed> parameter unless explicitly supplied there. Iterated effects use their
C<iterationCount> and internal time stepping.

Low-level typed effects can return a hash containing C<image>, C<volume>,
C<geometry>, and C<volumeSize>. Prefer C<render_dsl> for typed chains ending
in an image renderer; do not pass a typed bundle to C<encode_png>.
Bind typed input surfaces with C<inputTex3d> and C<inputGeo> in C<$inputs>.
Volume/geometry parameter defaults such as C<vol0> and C<geo0> are catalog
markers for the chain input; they do not select named resources. Only those
default markers or C<undef> are accepted in the parameter hash.

=head2 render_dsl($source, %options)

Compiles and renders a Polymorphic DSL string. Options are C<width>, C<height>
(default 512 each), C<seed> (1), C<time> (0), C<external_textures> (a hash of
named texture surfaces), C<seed_surfaces> (a hash such as C<< {o0 => $image} >>),
and C<external_inputs>: the MIDI, audio and mesh state of the reactive and mesh
effects, a hash with C<midiState> and C<audioState> (objects from
L<Math::Fractal::Noisemaker::ExternalInput>) and C<meshData> (the hash
C<pack_mesh_data_for_textures> returns, plus C<texWidth> and C<texHeight>).
C<synth/roll> reads C<midiState>, C<synth/scope> and C<synth/spectrum> read
C<audioState>, and render/meshLoader and render/meshRender require C<meshData>;
without state the reactive effects read zeros.
The program selects its output using C<render(oN)>; absent that directive,
the compiler selects the last written surface. Surfaces must be written before reading them,
unless supplied in C<seed_surfaces>. DSL errors include source locations where
available. See L<Math::Fractal::Noisemaker::DSL>.

=head2 meta()

Returns the cached bundle metadata hash. Treat it as read-only. Discover effects
and their parameter names, types, defaults, named choices, and UI ranges with:

    my $effects = meta()->{effects};
    print "$_\n" for sort keys %$effects;
    my $effect = $effects->{'synth/noise'};
    for my $name (@{ $effect->{paramOrder} }) {
        my $spec = $effect->{params}{$name};
        print "$name ($spec->{type})\n";
    }

=head2 bundle_dir()

Returns the installed bundle path, or C<NOISEMAKER_BUNDLE> when set. Set this
environment variable before loading metadata or rendering; caches are process
wide and do not support switching bundles mid-process. Kernels are executable
Perl, so a custom bundle must be trusted.

=head1 OBJECT INTERFACE

=head2 new(on_sink_error => sub { ... })

Creates a renderer with an independent sink manager. The optional callback
receives C<($error, $sink)>. By default, each sink that declares C<onError>
(or C<on_error>) receives its own isolated failures as C<< $sink->onError($error) >>.
Construction does not render anything.

=head2 render($source, %options)

Renders DSL with the same options as C<render_dsl>, then submits the image to
registered sinks. C<presentation_timestamp> optionally supplies the timestamp
in milliseconds; otherwise a monotonic clock supplies it. Sinks receive an
RGBA8/sRGB/straight-alpha descriptor with nominal fps 60. No playback pacing,
cross-frame simulation state, or background worker is created.

=head2 add_sink($sink)

Registers an object implementing C<configure>, C<submit>, and C<close>.
Returns an idempotent unsubscribe coderef which closes the sink. See
L<Math::Fractal::Noisemaker::SinkManager> for the callback contract.

=head2 should_defer_render(), shouldDeferRender()

Delegates directly to C<sink_manager->should_defer_render>. Returns true (1)
if any active registered output sink requests that rendering be deferred.

=head2 sink_manager()

Returns this renderer's sink manager.

=head2 create_frame_export_queue(%options)

Returns a L<Math::Fractal::Noisemaker::FrameExportQueue> with the CPU adapter.
Options are C<slots> (2 through 8; default 3) and C<on_error> (a coderef).
The caller owns this queue and must configure, poll, and close it separately.

=head2 dispose()

Closes all sinks. Repeated calls are harmless. Close errors are rethrown after
all sinks have been visited. The sink manager cannot be reused after disposal.

=cut
