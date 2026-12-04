package Math::Fractal::Noisemaker::Transpiler::Build;

# Regenerate the vendored Perl kernel bundle from the CDN.
#
# Pipeline: CDN::fetch_effect -> Preprocess::normalize -> Parser::parse ->
# Codegen::emit_perl -> write lib/Math/Fractal/Noisemaker/bundle/. Pure Perl.
#
#   perl -Ilib -MMath::Fractal::Noisemaker::Transpiler::Build -e run -- --all
#   (or scripts/build-bundle.pl [--all | --only a,b] [--update-lock])

use strict;
use warnings;
use Digest::SHA    ();
use Encode         ();
use File::Basename ();
use File::Path     ();
use File::Spec     ();
use File::Copy     ();
use File::Find     ();
use File::Temp     ();
use JSON::PP       ();
use Exporter 'import';

use Math::Fractal::Noisemaker::Transpiler::CDN qw(fetch_effect eligible_ids);
use Math::Fractal::Noisemaker::Transpiler::Preprocess  qw(normalize);
use Math::Fractal::Noisemaker::Transpiler::Parser      qw(parse);
use Math::Fractal::Noisemaker::Transpiler::Codegen     qw(emit_perl);
use Math::Fractal::Noisemaker::Transpiler::SharedEnums qw(%SHARED_ENUMS);
use Math::Fractal::Noisemaker::KernelCache ();

our @EXPORT_OK = qw(build run bundle_dir);
our $STATEFUL_REVISION = 'a024dc3a960cc44af454abc7aebce50456c194e6';

my $_JSON        = JSON::PP->new->utf8->canonical;
my $_JSON_PRETTY = JSON::PP->new->utf8->canonical->indent->indent_length(2)->space_after;
my @PUBLISHED_TEXTURES = qw(outputTex outputTex3d outputGeo outputXyz outputVel outputRgba);
my %_AUTHORED_STATEFUL = map { $_ => 1 } qw(
    filter/convolutionFeedback filter/feedback filter/motionBlur
    filter/temporalAberration points/attractor points/buddhabrot points/dla
    points/flock points/flow points/hydraulic points/lenia points/life
    points/physarum points/physical render/pointsBillboardRender
    render/pointsEmit render/pointsRender synth/cellularAutomata synth/mnca
    synth/navierStokes synth/reactionDiffusion
);

sub bundle_dir {
    my $here = File::Basename::dirname(__FILE__);    # .../Noisemaker/Transpiler
    return File::Spec->catdir($here, '..', 'bundle');
}

# Inline choices for member params that reference a shared enum by name only
# (the CDN bundle omits the name->index table). Mutates params in place.
sub _resolve_shared_enums {
    my ($params) = @_;
    for my $spec (values %$params) {
        next unless ref $spec eq 'HASH';
        next unless ($spec->{type} || '') eq 'member' && !$spec->{choices};
        my $choices = $SHARED_ENUMS{ $spec->{enum} || '' };
        $spec->{choices} = {%$choices} if $choices;
    }
}

sub runtime_defines {
    my ($params) = @_;
    my %out;
    for my $spec (values %$params) {
        next unless ref $spec eq 'HASH' && defined $spec->{define};
        $out{ $spec->{define} } = (($spec->{type} || '') eq 'float') ? 'float' : 'int';
    }
    return \%out;
}

sub infer_kind {
    my ($effect) = @_;
    my $namespace = $effect->{namespace} || '';
    return 'generator' if $namespace eq 'synth' || $namespace eq 'synth3d';
    return 'filter'    if $namespace eq 'filter3d';
    return 'mixer'     if $namespace eq 'mixer';
    return 'filter'    if $namespace eq 'points' || $namespace eq 'render';

    my $has_inputs = 0;
    my $external   = 0;
    for my $pass (@{ $effect->{passes} || [] }) {
        for my $value (values %{ $pass->{inputs} || {} }) {
            $has_inputs = 1;
            next if ref $value || !defined $value;
            next if $value eq 'inputTex' || $value eq 'outputTex';
            next if $value =~ /^_/ || $value =~ /^global_/;
            next if $value eq 'selfTex' || $value eq 'feedback';
            my $texture = $effect->{textures}{$value};
            next if $texture
                && defined $texture->{width} && ref($texture->{width}) eq ''
                && $texture->{width} =~ /^\d+(?:\.\d+)?$/
                && defined $texture->{height} && ref($texture->{height}) eq ''
                && $texture->{height} =~ /^\d+(?:\.\d+)?$/;
            $external = 1;
        }
    }
    return 'generator' unless $has_inputs;
    return $external ? 'mixer' : 'filter';
}

sub _key  { my ($eid, $program) = @_; "$eid:$program" }

# Behaviour of the pinned CPU oracle's generated kernels that their GLSL does
# not state; rendered parity is defined by those kernels.
#
# render3d and renderCubemap3d: the oracle's voxel march computes
# voxelToWorld([voxel[k] + max(step, ivec3(0))]), a number plus an int array,
# which JavaScript concatenates as strings and stores as NaN. tMaxVec starts
# all NaN and every comparison against it is false, so the march always takes
# its z branch with a NaN distance and only the starting voxel can produce a
# hit. voxelToWorld maps NaN to NaN, so the Perl kernels start from the same
# NaN bounds.
my $VOXEL_BOUNDS_SITE = q{$voxelBounds = $voxelToWorld__ivec3->($rt->binary('+', $voxel, }
    . q{$rt->component_wise('max', $step, $rt->construct(3, $rt->i(0), 'int')), 3, 'int'));};
my $VOXEL_BOUNDS_NAN = q{$voxelBounds = $rt->construct(3, 9**9**9 - 9**9**9);};

sub _oracle_compatibility {
    my ($key, $perl) = @_;
    if ($key eq 'render/render3d:render3d' || $key eq 'render/renderCubemap3d:renderCubemap3d') {
        my $count = ($perl =~ s{\Q$VOXEL_BOUNDS_SITE\E}{$VOXEL_BOUNDS_NAN}g);
        die "$key voxel-bounds site changed\n" unless $count == 1;
    }
    elsif ($key eq 'filter/grain:grain') {
        # The CPU kernel scales the exact uint32 PCG lane by 2^-32 in double
        # precision. Rounding the lane first shifts the animated noise phase.
        my $lane = q{$rt->swizzle($noise, 'x')};
        my $cast = '$rt->construct(1, ' . $lane . ')';
        my $scale = q{, $g->{UINT32_TO_FLOAT}, 1, 'float')};
        my $count = ($perl =~ s{\Q$cast$scale\E}{$lane$scale}g);
        die "$key hash-to-unit conversion changed\n" unless $count == 1;
    }
    elsif ($key eq 'filter/rotate:rot') {
        # The pinned CPU oracle lowers filter/rotate's `rotate2D(...) * uv` to
        # its metalRotateMat2Vec2 runtime call (noisemaker-for-cpu 844c436),
        # which writes the FMA-schedule product back into uv in place.
        my $site = ($perl =~ s{scalar do \{ \@\{\$uv\} = map \{ \$rt->f32\(\$_\) \} \@\{\(\$rt->matrix_mult\(\$rotate2D__float->\((.*?)\), \$uv, 2\)\)\}; \$uv \};}{\$rt->metal_rotate_mat2_vec2(\$rotate2D__float->($1), \$uv);});
        die "filter/rotate matrix-multiply site changed\n" unless $site == 1;
    }
    return $perl;
}
# The pinned CPU oracle lowers the Noise3D lattice hash to scalar uint32 words
# (noisemaker-for-cpu 8f6ad09, scalarizeNoise4dHash). Most of a volume render
# runs this hash, and the vector form spends its time in vector construction,
# swizzles and operator dispatch. The scalar form applies the same float32
# roundings and uint32 primitives to the same values in the same order, so the
# result bits do not change. A change to the emitted vector hash stops the build.
our $NOISE4D_VECTOR_HASH = <<'PERL';
    $hash4__vec4_vec4 = sub {
        my ($p, $k) = @_;
        $p = $rt->copy($p, 'float');
        $k = $rt->copy($k, 'float');
        my ($cpuLatticeOffset, $cpuSeedOffset, $ps, $q);
        $cpuSeedOffset = $rt->construct(1, $rt->binary('*', $_u_seed, $rt->f(0.10000000000000001), 1, 'float'));
        $cpuLatticeOffset = $rt->construct(4, $rt->binary('+', $k, $cpuSeedOffset, 4, 'float'));
        $ps = $rt->construct(4, $rt->binary('+', $p, $cpuLatticeOffset, 4, 'float'));
        $q = $rt->construct(4, $rt->binary('+', $rt->construct(4, $rt->construct(4, $rt->binary('*', $ps, $rt->f(1000), 4, 'float')), 'int'), $rt->i(65536), 4, 'int'), 'uint');
        scalar do { @{$q} = @{($rt->binary('+', $rt->binary('*', $q, $rt->i(1664525), 4, 'uint'), $rt->i(1013904223), 4, 'uint'))}; $q };
        $q = $rt->assign_swizzle($q, 'x', $rt->binary('+', $rt->swizzle($q, 'x'), $rt->binary('*', $rt->swizzle($q, 'y'), $rt->swizzle($q, 'z'), 1, 'uint'), 1, 'uint'));
        $q = $rt->assign_swizzle($q, 'y', $rt->binary('+', $rt->swizzle($q, 'y'), $rt->binary('*', $rt->swizzle($q, 'z'), $rt->swizzle($q, 'w'), 1, 'uint'), 1, 'uint'));
        $q = $rt->assign_swizzle($q, 'z', $rt->binary('+', $rt->swizzle($q, 'z'), $rt->binary('*', $rt->swizzle($q, 'w'), $rt->swizzle($q, 'x'), 1, 'uint'), 1, 'uint'));
        $q = $rt->assign_swizzle($q, 'w', $rt->binary('+', $rt->swizzle($q, 'w'), $rt->binary('*', $rt->swizzle($q, 'x'), $rt->swizzle($q, 'y'), 1, 'uint'), 1, 'uint'));
        scalar do { @{$q} = @{($rt->binary('^', $q, $rt->binary('>>', $q, $rt->i(16), 4, 'uint'), 4, 'uint'))}; $q };
        $q = $rt->assign_swizzle($q, 'x', $rt->binary('+', $rt->swizzle($q, 'x'), $rt->binary('*', $rt->swizzle($q, 'y'), $rt->swizzle($q, 'z'), 1, 'uint'), 1, 'uint'));
        $q = $rt->assign_swizzle($q, 'y', $rt->binary('+', $rt->swizzle($q, 'y'), $rt->binary('*', $rt->swizzle($q, 'z'), $rt->swizzle($q, 'w'), 1, 'uint'), 1, 'uint'));
        $q = $rt->assign_swizzle($q, 'z', $rt->binary('+', $rt->swizzle($q, 'z'), $rt->binary('*', $rt->swizzle($q, 'w'), $rt->swizzle($q, 'x'), 1, 'uint'), 1, 'uint'));
        $q = $rt->assign_swizzle($q, 'w', $rt->binary('+', $rt->swizzle($q, 'w'), $rt->binary('*', $rt->swizzle($q, 'x'), $rt->swizzle($q, 'y'), 1, 'uint'), 1, 'uint'));
        return $rt->binary('/', $rt->construct(1, $rt->binary('^', $rt->binary('^', $rt->binary('^', $rt->swizzle($q, 'x'), $rt->swizzle($q, 'y'), 1, 'uint'), $rt->swizzle($q, 'z'), 1, 'uint'), $rt->swizzle($q, 'w'), 1, 'uint')), $rt->f(4294967295), 1, 'float');
    };
PERL
our $NOISE4D_SCALAR_HASH = <<'PERL';
    $hash4__vec4_vec4 = sub {
        my ($p, $k) = @_;
        my $cpuSeedOffset = $rt->construct(1, $rt->binary('*', $_u_seed, $rt->f(0.10000000000000001), 1, 'float'));
        my ($q0, $q1, $q2, $q3) = map {
            my $lattice = Math::Fractal::Noisemaker::Runtime::f32(Math::Fractal::Noisemaker::Runtime::f32($k->[$_]) + $cpuSeedOffset);
            my $point = Math::Fractal::Noisemaker::Runtime::f32(Math::Fractal::Noisemaker::Runtime::f32($p->[$_]) + $lattice);
            $rt->construct(1, $rt->binary('+', $rt->construct(1, Math::Fractal::Noisemaker::Runtime::f32($point * $rt->f(1000)), 'int'), $rt->i(65536), 1, 'int'), 'uint');
        } 0 .. 3;
        if (Math::Fractal::Noisemaker::UintMath::IV64()) {
            # The words are uint32 values in 64-bit IVs. There, UintMath's umul, uadd,
            # ushr and uxor compute exactly these integer expressions.
            ($q0, $q1, $q2, $q3) = map { (((((($_ & 0xFFFF) * 1664525) + ((((($_ >> 16) & 0xFFFF) * 1664525) & 0xFFFF) << 16)) & 0xFFFFFFFF) + 1013904223) & 0xFFFFFFFF) } $q0, $q1, $q2, $q3;
            $q0 = (($q0 + (((($q1 & 0xFFFF) * $q2) + ((((($q1 >> 16) & 0xFFFF) * $q2) & 0xFFFF) << 16)) & 0xFFFFFFFF)) & 0xFFFFFFFF);
            $q1 = (($q1 + (((($q2 & 0xFFFF) * $q3) + ((((($q2 >> 16) & 0xFFFF) * $q3) & 0xFFFF) << 16)) & 0xFFFFFFFF)) & 0xFFFFFFFF);
            $q2 = (($q2 + (((($q3 & 0xFFFF) * $q0) + ((((($q3 >> 16) & 0xFFFF) * $q0) & 0xFFFF) << 16)) & 0xFFFFFFFF)) & 0xFFFFFFFF);
            $q3 = (($q3 + (((($q0 & 0xFFFF) * $q1) + ((((($q0 >> 16) & 0xFFFF) * $q1) & 0xFFFF) << 16)) & 0xFFFFFFFF)) & 0xFFFFFFFF);
            ($q0, $q1, $q2, $q3) = map { ($_ ^ (($_ >> 16) & 0xFFFFFFFF)) } $q0, $q1, $q2, $q3;
            $q0 = (($q0 + (((($q1 & 0xFFFF) * $q2) + ((((($q1 >> 16) & 0xFFFF) * $q2) & 0xFFFF) << 16)) & 0xFFFFFFFF)) & 0xFFFFFFFF);
            $q1 = (($q1 + (((($q2 & 0xFFFF) * $q3) + ((((($q2 >> 16) & 0xFFFF) * $q3) & 0xFFFF) << 16)) & 0xFFFFFFFF)) & 0xFFFFFFFF);
            $q2 = (($q2 + (((($q3 & 0xFFFF) * $q0) + ((((($q3 >> 16) & 0xFFFF) * $q0) & 0xFFFF) << 16)) & 0xFFFFFFFF)) & 0xFFFFFFFF);
            $q3 = (($q3 + (((($q0 & 0xFFFF) * $q1) + ((((($q0 >> 16) & 0xFFFF) * $q1) & 0xFFFF) << 16)) & 0xFFFFFFFF)) & 0xFFFFFFFF);
            return $rt->binary('/', $rt->construct(1, ((($q0 ^ $q1) ^ $q2) ^ $q3)), $rt->f(4294967295), 1, 'float');
        }
        ($q0, $q1, $q2, $q3) = map { Math::Fractal::Noisemaker::UintMath::uadd(Math::Fractal::Noisemaker::UintMath::umul($_, 1664525), 1013904223) } $q0, $q1, $q2, $q3;
        $q0 = Math::Fractal::Noisemaker::UintMath::uadd($q0, Math::Fractal::Noisemaker::UintMath::umul($q1, $q2));
        $q1 = Math::Fractal::Noisemaker::UintMath::uadd($q1, Math::Fractal::Noisemaker::UintMath::umul($q2, $q3));
        $q2 = Math::Fractal::Noisemaker::UintMath::uadd($q2, Math::Fractal::Noisemaker::UintMath::umul($q3, $q0));
        $q3 = Math::Fractal::Noisemaker::UintMath::uadd($q3, Math::Fractal::Noisemaker::UintMath::umul($q0, $q1));
        ($q0, $q1, $q2, $q3) = map { Math::Fractal::Noisemaker::UintMath::uxor($_, Math::Fractal::Noisemaker::UintMath::ushr($_, 16)) } $q0, $q1, $q2, $q3;
        $q0 = Math::Fractal::Noisemaker::UintMath::uadd($q0, Math::Fractal::Noisemaker::UintMath::umul($q1, $q2));
        $q1 = Math::Fractal::Noisemaker::UintMath::uadd($q1, Math::Fractal::Noisemaker::UintMath::umul($q2, $q3));
        $q2 = Math::Fractal::Noisemaker::UintMath::uadd($q2, Math::Fractal::Noisemaker::UintMath::umul($q3, $q0));
        $q3 = Math::Fractal::Noisemaker::UintMath::uadd($q3, Math::Fractal::Noisemaker::UintMath::umul($q0, $q1));
        return $rt->binary('/', $rt->construct(1, Math::Fractal::Noisemaker::UintMath::uxor(Math::Fractal::Noisemaker::UintMath::uxor(Math::Fractal::Noisemaker::UintMath::uxor($q0, $q1), $q2), $q3)), $rt->f(4294967295), 1, 'float');
    };
PERL

sub _scalarize_noise4d_hash {
    my ($key, $perl) = @_;
    return $perl unless $key eq 'synth3d/noise3d:precompute';
    die "$key uses JavaScript-native integer lowering\n" if $perl =~ /js_native_ints/;
    my $count = ($perl =~ s{\Q$NOISE4D_VECTOR_HASH\E}{$NOISE4D_SCALAR_HASH}g);
    die "$key hash4 changed\n" unless $count == 1;
    return $perl;
}
sub _file { my ($key) = @_; (my $f = $key) =~ s{[/:]}{__}g; "$f.pl" }

sub _read_json {
    my ($path) = @_;
    open my $fh, '<:raw', $path or return undef;
    local $/;
    return $_JSON->decode(scalar <$fh>);
}

sub _write_raw {
    my ($path, $text) = @_;
    File::Path::make_path(File::Basename::dirname($path));
    open my $fh, '>:raw', $path or die "cannot write $path: $!\n";
    print {$fh} $text or die "cannot write $path: $!\n";
    close $fh or die "cannot close $path: $!\n";
}

# Stage on the same filesystem. A rejected build never changes the installed
# bundle. If publication fails, restore the previous directory; retain its
# backup for recovery if the filesystem also refuses that restoration.
sub _publish_bundle {
    my ($out_dir, $files, $bundle) = @_;
    die "bundle directory must not be a symlink\n" if -l $out_dir;
    my $parent = File::Basename::dirname($out_dir);
    File::Path::make_path($parent);
    my $work = File::Temp::tempdir('.bundle-build-XXXXXX', DIR => $parent, CLEANUP => 0);
    my ($stage, $backup) = ("$work/new", "$work/previous");
    my $ok = eval {
        File::Path::make_path($stage);
        if (-d $out_dir) {
            File::Find::find({ no_chdir => 1, wanted => sub {
                my $src = $File::Find::name;
                die "bundle contains a symlink: $src\n" if -l $src;
                return if $src eq $out_dir;
                my $dst = File::Spec->catfile($stage, File::Spec->abs2rel($src, $out_dir));
                if (-d $src) { File::Path::make_path($dst) }
                elsif (-f $src) {
                    File::Path::make_path(File::Basename::dirname($dst));
                    File::Copy::copy($src, $dst) or die "cannot stage $src: $!\n";
                }
            }}, $out_dir);
        }
        _write_raw(File::Spec->catfile($stage, $_), $files->{$_}) for sort keys %$files;
        for my $effect (values %{ $bundle->{effects} }) {
            for my $pass (@{ $effect->{passes} }) {
                next unless defined $pass->{key};
                my $path = File::Spec->catfile($stage, 'kernels', 'perl', _file($pass->{key}));
                die "candidate bundle is missing kernel $pass->{key}\n" unless -f $path;
            }
        }
        my $had_old = -e $out_dir;
        rename($out_dir, $backup) or die "cannot preserve $out_dir: $!\n" if $had_old;
        unless (rename($stage, $out_dir)) {
            my $error = $!;
            if ($had_old) {
                rename($backup, $out_dir)
                    or die "cannot restore bundle; previous bundle retained at $backup: $!\n";
            }
            die "cannot publish $out_dir: $error\n";
        }
        1;
    };
    my $error = $@;
    File::Path::remove_tree($work) if $ok || !-e $backup;
    die $error unless $ok;
}

sub _preserve_stateful {
    my ($bundle, $old_bundle) = @_;
    my @ids = sort grep {
        $_AUTHORED_STATEFUL{$_} && $old_bundle->{effects}{$_}{iterated}
    } keys %{ $old_bundle->{effects} || {} };
    return undef unless @ids;

    my $revision = $old_bundle->{provenance}{statefulRevision};
    die "stateful bundle revision is missing or stale; expected $STATEFUL_REVISION\n"
        unless defined $revision && $revision eq $STATEFUL_REVISION;

    for my $id (@ids) {
        $bundle->{effects}{$id} = {
            %{ $old_bundle->{effects}{$id} },
            domain => $old_bundle->{effects}{$id}{domain} || 'image',
        };
    }
    $bundle->{provenance}{statefulRevision} = $STATEFUL_REVISION;
    return $STATEFUL_REVISION;
}

sub build {
    my ($ids, %opt) = @_;
    die "build requires at least one effect id\n" unless ref $ids eq 'ARRAY' && @$ids;
    my $out_dir     = File::Spec->rel2abs(defined $opt{out_dir} ? $opt{out_dir} : bundle_dir());
    my $update_lock = $opt{update_lock} ? 1 : 0;
    my $lock_path   = File::Spec->catfile($out_dir, 'bundle-lock.json');
    my $metadata_path = File::Spec->catfile($out_dir, 'metadata.json');
    my $old         = _read_json($lock_path) || { hashes => {} };
    my $old_bundle  = _read_json($metadata_path) || { effects => {}, provenance => {} };
    my %authored = map { $_ => $old_bundle->{effects}{$_} } grep {
        $_AUTHORED_STATEFUL{$_} && $old_bundle->{effects}{$_}{iterated}
    } keys %{ $old_bundle->{effects} || {} };
    my %requested = map { $_ => 1 } @$ids;
    my @build_ids = (@$ids, grep { !$requested{$_} } sort keys %authored);
    my %hashes    = %{ $old->{hashes} || {} };
    my @drift;
    my $bundle = {
        provenance => {
            source  => 'shaders.noisedeck.app CDN',
            version => $Math::Fractal::Noisemaker::Transpiler::CDN::CDN_VERSION,
            base    => $Math::Fractal::Noisemaker::Transpiler::CDN::CDN_BASE,
        },
        effects => {},
    };
    my $n_ok = 0;
    my %files;
    my $stateful_revision = _preserve_stateful($bundle, $old_bundle);
    for my $eid (@build_ids) {
        my $eff = eval { fetch_effect($eid) };
        if (!$eff) {
            die "cannot fetch $eid: " . ($@ || "no effect returned\n");
        }
        _resolve_shared_enums($eff->{params});
        my $defines = runtime_defines($eff->{params});
        my $source_passes = $eff->{passes};
        if ($authored{$eid}) {
            my %seen;
            $source_passes = [map {
                my $key = $_->{key};
                my ($program) = $key =~ /^\Q$eid\E:(.+)$/;
                die "invalid authored kernel key $key for $eid\n" unless defined $program;
                +{program => $program};
            } grep { defined $_->{key} && !$seen{$_->{key}}++ } @{ $authored{$eid}{passes} || [] }];
        }
        my @passes;
        for my $p (@$source_passes) {
            my $glsl = $eff->{programs}{ $p->{program} };
            if (!defined $glsl) {
                # A pass without GLSL is a CPU-only draw op (e.g. wormhole's
                # point-scatter deposit). Keep it so the renderer can run its
                # native adapter; it has no transpiled kernel key.
                if ($p->{drawMode}) {
                    my %pass = %$p;
                    $pass{key}      = undef;
                    $pass{inputs}   ||= {};
                    $pass{outputs}  ||= {};
                    $pass{uniforms} ||= {};
                    push @passes, \%pass;
                    next;
                }
                die "missing GLSL for $eid:$p->{program}\n";
            }
            my $key = _key($eid, $p->{program});
            (my $stripped = $glsl) =~ s/^\s+|\s+$//g;
            my $h = Digest::SHA::sha256_hex(Encode::encode('UTF-8', $stripped));
            if ($authored{$eid}) {
                my $locked = $old->{hashes}{$key};
                die "authored source hash is missing for $key\n" unless defined $locked;
                if ($h ne $locked) {
                    # Decode observed template escapes in one pass, preserving
                    # backslash pairs. The authored lock must verify the result.
                    (my $decoded = $glsl) =~ s{(\\\\)|\\(?:u([0-9A-Fa-f]{4})|x([0-9A-Fa-f]{2})|(`))}{
                        defined $1 ? $1 : defined $2 ? chr(hex($2)) : defined $3 ? chr(hex($3)) : $4
                    }ge;
                    (my $trimmed = $decoded) =~ s/^\s+|\s+$//g;
                    my $decoded_hash = Digest::SHA::sha256_hex(Encode::encode('UTF-8', $trimmed));
                    die "authored source hash drift for $key\n" unless $decoded_hash eq $locked;
                    ($glsl, $h) = ($decoded, $decoded_hash);
                }
            }
            my $perl = eval {
                my $norm = normalize($glsl, $defines, $key);
                my $ast  = parse($norm->{source}, $glsl);
                _scalarize_noise4d_hash($key, _oracle_compatibility($key, emit_perl($ast, $norm->{outputs},
                    $norm->{varyings}, $eid, {constant_divisors => $defines})));
            };
            if (!defined $perl) {
                die "cannot compile $key: $@";
            }
            Math::Fractal::Noisemaker::KernelCache::load_kernel($perl, $key);
            $files{File::Spec->catfile('kernels', 'perl', _file($key))} = $perl;
            push @drift, $key
                if $old->{hashes} && $old->{hashes}{$key} && $old->{hashes}{$key} ne $h;
            $hashes{$key} = $h;
            $n_ok++;
            my %pass = %$p;
            $pass{key}      = $key;
            $pass{inputs}   ||= {};
            $pass{outputs}  ||= {};
            $pass{uniforms} ||= {};
            push @passes, \%pass;
        }
        if ($authored{$eid}) {
            # Keep the authored CPU pass graph, but publish the texture names
            # declared by the selected engine version.
            my $entry = $bundle->{effects}{$eid};
            delete @$entry{@PUBLISHED_TEXTURES};
            $entry->{$_} = $eff->{$_} for grep { defined $eff->{$_} } @PUBLISHED_TEXTURES;
            $entry->{textureOrder} = $eff->{textureOrder}
                if $eff->{textureOrder} && keys(%{ $entry->{textures} || {} }) > 1;
            my %source_pass = map { $_->{name} => $_ } grep { defined $_->{name} } @{ $eff->{passes} };
            for my $pass (@{ $entry->{passes} }) {
                my $source = defined $pass->{name} && $source_pass{$pass->{name}};
                next unless $source && $pass->{program} eq $source->{program};
                for my $order (qw(outputOrder storageTextureOrder)) {
                    $pass->{$order} = $source->{$order} if $source->{$order};
                }
            }
            next;
        }
        die "effect $eid has no renderable passes\n" unless @passes;
        $bundle->{effects}{$eid} = {
            namespace => $eff->{namespace},
            func      => $eff->{func},
            kind      => infer_kind($eff),
            params    => $eff->{params},
            # Definition order of params — the oracle binds positional DSL args
            # and mixer surface feeds by this order; JSON hashes don't keep it.
            paramOrder => ($eff->{paramOrder} || [sort keys %{ $eff->{params} }]),
            textures   => ($eff->{textures} || {}),
            passes     => \@passes,
        };
        $bundle->{effects}{$eid}{externalTexture} = $eff->{externalTexture}
            if $eff->{externalTexture};
        $bundle->{effects}{$eid}{textureOrder} = $eff->{textureOrder}
            if $eff->{textureOrder};
        $bundle->{effects}{$eid}{paramAliases} = $eff->{paramAliases}
            if $eff->{paramAliases};
        for my $field ('domain', 'loopRole', @PUBLISHED_TEXTURES) {
            $bundle->{effects}{$eid}{$field} = $eff->{$field}
                if defined $eff->{$field};
        }
        $bundle->{effects}{$eid}{iterated} = $eff->{iterated} ? JSON::PP::true : JSON::PP::false
            if exists $eff->{iterated};
    }
    if (@drift && !$update_lock) {
        die "SHADER DRIFT vs bundle-lock.json (" . scalar(@drift) . "): "
            . join(', ', @drift[0 .. (@drift > 8 ? 7 : $#drift)])
            . "\nRe-run with --update-lock to accept.\n";
    }
    my $new_lock = {
        source  => $Math::Fractal::Noisemaker::Transpiler::CDN::CDN_BASE,
        version => $Math::Fractal::Noisemaker::Transpiler::CDN::CDN_VERSION,
        hashes  => \%hashes,
    };
    $new_lock->{statefulRevision} = $stateful_revision if defined $stateful_revision;
    $files{'metadata.json'} = $_JSON_PRETTY->encode($bundle);
    $files{'bundle-lock.json'} = $_JSON_PRETTY->encode($new_lock);
    _publish_bundle($out_dir, \%files, $bundle);
    printf "wrote %d effect(s) (%d programs) from CDN %s\n",
        scalar(keys %{ $bundle->{effects} }), $n_ok,
        $Math::Fractal::Noisemaker::Transpiler::CDN::CDN_VERSION;
}

sub run {
    my @argv = @_ ? @_ : @ARGV;
    my $ids;
    if (grep { $_ eq '--all' } @argv) {
        $ids = eligible_ids();
    }
    elsif (my ($i) = grep { $argv[$_] eq '--only' } 0 .. $#argv) {
        die "--only requires a comma-separated effect-id list\n"
            if $i >= $#argv || $argv[ $i + 1 ] =~ /^--/;
        $ids = [split /,/, $argv[ $i + 1 ]];
    }
    else {
        $ids = ['synth/solid', 'filter/invert'];
    }
    build($ids, update_lock => scalar(grep { $_ eq '--update-lock' } @argv));
}

1;

__END__

=head1 NAME

Math::Fractal::Noisemaker::Transpiler::Build - regenerate a Perl shader bundle

=head1 SYNOPSIS

    perl scripts/build-bundle.pl --all

=head1 DEVELOPER INTERFACE

This is a maintainer tool; installed rendering uses the checked-in bundle and
does not fetch shaders. C<build>, C<run>, and C<bundle_dir> are optional exports.

C<build(\@effect_ids, out_dir =E<gt> $directory, update_lock =E<gt> 0)> fetches,
parses, and compiles every requested effect. Source or compilation failures,
missing kernels, and unaccepted source-hash changes throw exceptions and leave
the previous bundle unchanged. The complete candidate is staged on the same
filesystem before publication. Do not run concurrent builders or readers while
replacing a bundle. If filesystem recovery fails, the error identifies the
preserved previous directory for manual recovery.

C<update_lock =E<gt> 1> explicitly accepts source changes. Review the resulting
diff and rerun parity; hashes record inputs, not proof of rendering equivalence.
Authored stateful effects are preserved from their pinned existing bundle.
An explicit subset produces metadata for that subset plus preserved authored
stateful effects; use C<--all> for a complete release bundle.

C<run(@arguments)> implements the build script's C<--all>, C<--only id,id>, and
C<--update-lock> switches. C<bundle_dir()> returns the default output directory.
The CDN source can be selected with C<NM_SHADER_CDN> and C<NM_SHADER_VERSION>;
existing cached inputs may be used. Never rebuild the bundle during installation.

=cut
